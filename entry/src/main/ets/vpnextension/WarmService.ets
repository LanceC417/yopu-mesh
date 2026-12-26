import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { isSafeIdText } from '../common/OpId';
import { isValidHostname, isValidTunAddress } from '../common/VpnParams';

const TAG = 'YMeshWarm';
const DOMAIN = 0x0000;
const MAX_CLIENTS: number = 4;
const MAX_BUFFER_CHARS: number = 4096;
const MAX_LINE_CHARS: number = 512;
const MAX_REQUEST_ID: number = 32;
const MAX_OP_ID: number = 64;

/** 扩展进程侧的命令处理器。noteIncoming 在命令入队时立即通知最新连接意图，以便中止在途旧操作。 */
export interface WarmCommandHandler {
  noteIncoming(opId: string, head: string): void;
  handleCommand(command: string, opId: string): Promise<string>;
}

interface QueuedCommand {
  client: socket.LocalSocketConnection;
  id: string;
  opId: string;
  command: string;
}

/**
 * VPN 扩展进程内的本地 socket 服务：接收 UI 的请求并按行回复。
 * 线路格式：`<请求ID> <操作ID> <命令> [参数...]\n` -> `<请求ID> <回复>\n`。
 * 请求 ID 用于匹配回复；操作 ID 贯穿 UI → 扩展 → Rust 用于判断意图新旧与本次挂载归属。
 * 仅接受沙箱内（同应用 filesDir）连接，同时限制客户端数量、缓冲长度、命令长度、opId 格式与命令白名单。
 */
export class WarmSocketServer {
  private server: socket.LocalSocketServer;
  private clients: Map<number, socket.LocalSocketConnection> = new Map();
  private buffers: Map<number, Uint8Array> = new Map();
  private queue: QueuedCommand[] = [];
  private working: boolean = false;
  private socketPath: string;
  private handler: WarmCommandHandler;
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private encoder: util.TextEncoder = new util.TextEncoder();

  constructor(context: common.Context, handler: WarmCommandHandler) {
    this.server = socket.constructLocalSocketServerInstance();
    this.socketPath = `${context.filesDir}/ymesh.sock`;
    this.handler = handler;
  }

  async start(): Promise<void> {
    await this.cleanup();
    try {
      await this.server.listen({ address: this.socketPath });
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'listen failed code=%{public}d', err.code);
      throw new Error('listen_failed');
    }
    this.server.on('connect', (client: socket.LocalSocketConnection) => {
      if (this.clients.size >= MAX_CLIENTS) {
        hilog.warn(DOMAIN, TAG, 'too many clients, rejecting connection');
        try {
          client.close();
        } catch (error) {
          // 忽略关闭异常。
        }
        return;
      }
      this.clients.set(client.clientId, client);
      this.buffers.set(client.clientId, new Uint8Array(0));
      client.on('message', (info: socket.LocalSocketMessageInfo) => {
        this.onMessage(client, info);
      });
      client.on('close', () => {
        client.off('message');
        this.clients.delete(client.clientId);
        this.buffers.delete(client.clientId);
        // 客户端断开后丢弃其尚未执行的排队命令，避免旧 UI 的迟到命令影响新操作。
        this.queue = this.queue.filter((item: QueuedCommand) => item.client.clientId !== client.clientId);
      });
    });
  }

  private onMessage(client: socket.LocalSocketConnection, info: socket.LocalSocketMessageInfo): void {
    const chunk = new Uint8Array(info.message);
    const previous = this.buffers.get(client.clientId) ?? new Uint8Array(0);
    if (previous.length + chunk.length > MAX_BUFFER_CHARS * 4) {
      hilog.warn(DOMAIN, TAG, 'client buffer overflow, closing');
      this.closeClient(client);
      return;
    }
    const merged = new Uint8Array(previous.length + chunk.length);
    merged.set(previous, 0);
    merged.set(chunk, previous.length);
    let offset = 0;
    for (let i = 0; i < merged.length; i++) {
      if (merged[i] === 0x0a) {
        const lineBytes = merged.subarray(offset, i);
        offset = i + 1;
        this.handleLine(client, lineBytes);
      }
    }
    this.buffers.set(client.clientId, merged.subarray(offset));
  }

  private sanitizeReply(reply: string): string {
    let out = '';
    for (let i = 0; i < reply.length && out.length < 512; i++) {
      const code = reply.charCodeAt(i);
      out += (code === 10 || code === 13) ? ' ' : reply.charAt(i);
    }
    return out;
  }

  /** 验证命令格式与白名单，返回规范化命令，非法返回 null 并给出错误码。 */
  private validateCommand(raw: string): string | null {
    const parts: string[] = [];
    let start = 0;
    for (let i = 0; i <= raw.length; i++) {
      if (i === raw.length || raw.charCodeAt(i) === 32) {
        if (i > start) {
          parts.push(raw.substring(start, i));
        } else if (i < raw.length) {
          // 连续空格视为非法。
          return null;
        }
        start = i + 1;
      }
    }
    if (parts.length === 0) {
      return null;
    }
    const head = parts[0];
    if (head === 'ping' || head === 'refresh' || head === 'inspect' || head === 'disconnect' || head === 'release') {
      return parts.length === 1 ? head : null;
    }
    if (head === 'connect') {
      if (parts.length !== 3) {
        return null;
      }
      const address = parts[1];
      const hostname = parts[2];
      if (!isValidTunAddress(address) || !isValidHostname(hostname)) {
        return null;
      }
      return 'connect ' + address + ' ' + hostname;
    }
    return null;
  }

  private handleLine(client: socket.LocalSocketConnection, lineBytes: Uint8Array): void {
    let line = '';
    try {
      line = this.decoder.decodeToString(lineBytes).trim();
    } catch (error) {
      return;
    }
    if (line.length === 0) {
      return;
    }
    if (line.length > MAX_LINE_CHARS) {
      this.closeClient(client);
      return;
    }
    const firstSpace = line.indexOf(' ');
    if (firstSpace <= 0) {
      void this.sendLine(client, '0 ERR:protocol');
      return;
    }
    const id = line.substring(0, firstSpace);
    const rest = line.substring(firstSpace + 1);
    const secondSpace = rest.indexOf(' ');
    if (secondSpace <= 0) {
      void this.sendLine(client, '0 ERR:protocol');
      return;
    }
    const opId = rest.substring(0, secondSpace);
    const rawCommand = rest.substring(secondSpace + 1).trim();
    if (!isSafeIdText(id, MAX_REQUEST_ID) || !isSafeIdText(opId, MAX_OP_ID) || rawCommand.length === 0) {
      void this.sendLine(client, (isSafeIdText(id, MAX_REQUEST_ID) ? id : '0') + ' ERR:protocol');
      return;
    }
    const command = this.validateCommand(rawCommand);
    if (command === null) {
      void this.sendLine(client, id + ' ERR:args');
      return;
    }
    const head = command.indexOf(' ') > 0 ? command.substring(0, command.indexOf(' ')) : command;
    if (head === 'connect' || head === 'disconnect' || head === 'release') {
      // 先更新最新意图（立即作废旧操作），再入队串行执行。
      this.handler.noteIncoming(opId, head);
    }
    this.queue.push({ client: client, id: id, opId: opId, command: command });
    if (!this.working) {
      void this.drain();
    }
  }

  private async drain(): Promise<void> {
    if (this.working) {
      return;
    }
    this.working = true;
    try {
      while (this.queue.length > 0) {
        const item = this.queue.shift() as QueuedCommand;
        let reply = 'ERR:failed';
        try {
          reply = await this.handler.handleCommand(item.command, item.opId);
        } catch (error) {
          reply = 'ERR:failed';
        }
        if (reply.length === 0) {
          reply = 'ERR:empty';
        }
        reply = this.sanitizeReply(reply);
        await this.sendLine(item.client, item.id + ' ' + reply);
      }
    } finally {
      this.working = false;
    }
  }

  private async sendLine(client: socket.LocalSocketConnection, text: string): Promise<void> {
    try {
      const encoded = this.encoder.encodeInto(text + '\n');
      const exact = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + encoded.byteLength);
      await client.send({ data: exact, encoding: 'utf-8' });
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'send reply failed');
    }
  }

  private closeClient(client: socket.LocalSocketConnection): void {
    this.clients.delete(client.clientId);
    this.buffers.delete(client.clientId);
    this.queue = this.queue.filter((item: QueuedCommand) => item.client.clientId !== client.clientId);
    try {
      client.off('message');
      client.off('close');
      client.close();
    } catch (error) {
      // 忽略关闭异常。
    }
  }

  async stop(): Promise<void> {
    const connections: socket.LocalSocketConnection[] = [];
    this.clients.forEach((client: socket.LocalSocketConnection) => {
      connections.push(client);
    });
    this.clients.clear();
    this.buffers.clear();
    this.queue = [];
    for (let i = 0; i < connections.length; i++) {
      const client = connections[i];
      try {
        client.off('message');
        client.off('close');
        await client.close();
      } catch (error) {
        // 忽略关闭异常。
      }
    }
    try {
      this.server.off('connect');
    } catch (error) {
      // 忽略。
    }
    await this.cleanup();
  }

  private async cleanup(): Promise<void> {
    try {
      if (await fileIo.access(this.socketPath)) {
        await fileIo.unlink(this.socketPath);
      }
    } catch (error) {
      // 无残留文件。
    }
  }
}
