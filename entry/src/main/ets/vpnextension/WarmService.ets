import { socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';

const TAG = 'YMeshWarm';
const DOMAIN = 0x0000;
const MAX_CLIENTS: number = 4;
const MAX_BUFFER_CHARS: number = 4096;
const MAX_LINE_CHARS: number = 1024;

/** 扩展进程侧的命令处理器：connect / disconnect / release 等（不含请求 ID）。 */
export interface WarmCommandHandler {
  handleCommand(command: string): Promise<string>;
}

interface QueuedCommand {
  client: socket.LocalSocketConnection;
  id: string;
  command: string;
}

/**
 * VPN 扩展进程内的本地 socket 服务：接收 UI 的请求并按行回复。
 * 线路格式：`<请求ID> <命令>\n` -> `<请求ID> <回复>\n`；请求 ID 用于让客户端丢弃超时后的迟到回复。
 * 仅接受沙箱内（同应用 filesDir）连接，同时限制客户端数量、缓冲长度与命令长度，按 UTF-8 编解码。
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
    await this.server.listen({ address: this.socketPath });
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

  private isSafeId(id: string): boolean {
    if (id.length < 1 || id.length > 32) {
      return false;
    }
    for (let i = 0; i < id.length; i++) {
      const code = id.charCodeAt(i);
      const alpha = (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
      if (!alpha && code !== 95 && code !== 45) {
        return false;
      }
    }
    return true;
  }

  private sanitizeReply(reply: string): string {
    let out = '';
    for (let i = 0; i < reply.length && out.length < 512; i++) {
      const code = reply.charCodeAt(i);
      out += (code === 10 || code === 13) ? ' ' : reply.charAt(i);
    }
    return out;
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
    const space = line.indexOf(' ');
    let id = '0';
    let command = line;
    if (space > 0) {
      id = line.substring(0, space);
      command = line.substring(space + 1).trim();
    }
    if (!this.isSafeId(id) || command.length === 0) {
      void this.sendLine(client, '0 ERR:protocol');
      return;
    }
    this.queue.push({ client: client, id: id, command: command });
    if (!this.working) {
      void this.drain();
    }
  }

  private async drain(): Promise<void> {
    this.working = true;
    try {
      while (this.queue.length > 0) {
        const item = this.queue.shift() as QueuedCommand;
        let reply = 'ERR:failed';
        try {
          reply = await this.handler.handleCommand(item.command);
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
