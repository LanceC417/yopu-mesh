import { socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'YMeshWarm';
const DOMAIN = 0x0000;

/** 扩展进程侧的命令处理器：connect / disconnect 等。 */
export interface WarmCommandHandler {
  handleCommand(command: string): Promise<string>;
}

/** VPN 扩展进程内的本地 socket 服务：接收 UI 的 connect/disconnect 指令并回复单行结果。 */
export class WarmSocketServer {
  private server: socket.LocalSocketServer;
  private clients: Map<number, socket.LocalSocketConnection> = new Map();
  private buffers: Map<number, string> = new Map();
  private socketPath: string;
  private handler: WarmCommandHandler;

  constructor(context: common.Context, handler: WarmCommandHandler) {
    this.server = socket.constructLocalSocketServerInstance();
    this.socketPath = `${context.filesDir}/ymesh.sock`;
    this.handler = handler;
  }

  async start(): Promise<void> {
    await this.cleanup();
    await this.server.listen({ address: this.socketPath });
    this.server.on('connect', (client: socket.LocalSocketConnection) => {
      this.clients.set(client.clientId, client);
      this.buffers.set(client.clientId, '');
      client.on('message', (info: socket.LocalSocketMessageInfo) => {
        this.onMessage(client, info).catch((error: Error) => {
          hilog.warn(DOMAIN, TAG, 'message failed: %{public}s', error.message);
        });
      });
      client.on('close', () => {
        client.off('message');
        this.clients.delete(client.clientId);
        this.buffers.delete(client.clientId);
      });
    });
  }

  private async onMessage(client: socket.LocalSocketConnection, info: socket.LocalSocketMessageInfo): Promise<void> {
    const bytes = new Uint8Array(info.message);
    let chunk = '';
    for (let i = 0; i < bytes.length; i++) {
      chunk += String.fromCharCode(bytes[i]);
    }
    let buf = (this.buffers.get(client.clientId) ?? '') + chunk;
    let index = buf.indexOf('\n');
    while (index >= 0) {
      const line = buf.substring(0, index).trim();
      buf = buf.substring(index + 1);
      if (line.length > 0) {
        const reply = await this.handler.handleCommand(line);
        await this.sendLine(client, reply);
      }
      index = buf.indexOf('\n');
    }
    this.buffers.set(client.clientId, buf);
  }

  private async sendLine(client: socket.LocalSocketConnection, text: string): Promise<void> {
    const bytes = new Uint8Array(text.length + 1);
    for (let i = 0; i < text.length; i++) {
      bytes[i] = text.charCodeAt(i) & 0xff;
    }
    bytes[text.length] = 0x0a;
    await client.send({ data: bytes.buffer, encoding: 'utf-8' });
  }

  async stop(): Promise<void> {
    const connections: socket.LocalSocketConnection[] = [];
    this.clients.forEach((client: socket.LocalSocketConnection) => {
      connections.push(client);
    });
    this.clients.clear();
    this.buffers.clear();
    for (let i = 0; i < connections.length; i++) {
      const client = connections[i];
      client.off('message');
      client.off('close');
      try {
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
