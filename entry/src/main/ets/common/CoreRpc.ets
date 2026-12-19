import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';

interface PendingReply {
  id: string;
  resolve: (line: string) => void;
  reject: (error: Error) => void;
}

const MAX_BUFFER_CHARS: number = 8192;

/**
 * UI 进程侧访问 VPN 扩展进程本地 socket 的轻量客户端（单请求串行，UTF-8 按 LF 分帧）。
 * 每个请求带唯一 ID，回复中的 ID 不匹配时视为超时后的迟到回复直接丢弃。
 */
export class CoreRpc {
  private static instance: CoreRpc | null = null;
  private client: socket.LocalSocket | null = null;
  private buffer: string = '';
  private pending: PendingReply | null = null;
  private chain: Promise<void> = Promise.resolve();
  private requestSeq: number = 0;
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private encoder: util.TextEncoder = new util.TextEncoder();

  static getInstance(): CoreRpc {
    if (CoreRpc.instance === null) {
      CoreRpc.instance = new CoreRpc();
    }
    return CoreRpc.instance;
  }

  isConnected(): boolean {
    return this.client !== null;
  }

  async connect(filesDir: string): Promise<void> {
    if (this.client !== null) {
      return;
    }
    const sock = socket.constructLocalSocketInstance();
    try {
      await sock.connect({ address: { address: `${filesDir}/ymesh.sock` }, timeout: 1200 });
    } catch (error) {
      try {
        await sock.close();
      } catch (closeError) {
        // 忽略。
      }
      throw error as Error;
    }
    this.client = sock;
    this.buffer = '';
    sock.on('message', (info: socket.LocalSocketMessageInfo) => {
      if (this.client === sock) {
        this.onData(info);
      }
    });
    sock.on('close', () => {
      if (this.client === sock) {
        this.client = null;
        this.buffer = '';
        this.failPending(new Error('socket closed'));
      }
    });
  }

  private onData(info: socket.LocalSocketMessageInfo): void {
    let chunk = '';
    try {
      chunk = this.decoder.decodeToString(new Uint8Array(info.message));
    } catch (error) {
      return;
    }
    this.buffer += chunk;
    if (this.buffer.length > MAX_BUFFER_CHARS && this.buffer.indexOf('\n') < 0) {
      this.buffer = '';
      this.failPending(new Error('protocol'));
      return;
    }
    let index = this.buffer.indexOf('\n');
    while (index >= 0) {
      const line = this.buffer.substring(0, index).replace('\r', '');
      this.buffer = this.buffer.substring(index + 1);
      this.handleLine(line);
      index = this.buffer.indexOf('\n');
    }
  }

  private handleLine(line: string): void {
    const pending = this.pending;
    if (pending === null) {
      return;
    }
    const space = line.indexOf(' ');
    if (space <= 0) {
      return;
    }
    const id = line.substring(0, space);
    if (id !== pending.id) {
      // 超时请求的迟到回复：丢弃，不能冒充当前请求的结果。
      return;
    }
    const payload = line.substring(space + 1);
    this.pending = null;
    pending.resolve(payload);
  }

  private failPending(error: Error): void {
    const pending = this.pending;
    this.pending = null;
    if (pending !== null) {
      pending.reject(error);
    }
  }

  async close(): Promise<void> {
    const sock = this.client;
    this.client = null;
    this.buffer = '';
    this.failPending(new Error('socket closed'));
    if (sock !== null) {
      try {
        sock.off('message');
        sock.off('close');
        await sock.close();
      } catch (error) {
        // 忽略关闭异常。
      }
    }
  }

  /** 发送一条命令并等待单行回复（如 connect / disconnect / release / ping）。 */
  request(command: string, timeoutMs: number): Promise<string> {
    const task = this.chain.then(() => this.doRequest(command, timeoutMs));
    this.chain = task.then(() => undefined, () => undefined);
    return task;
  }

  private doRequest(command: string, timeoutMs: number): Promise<string> {
    return new Promise<string>((resolve: (line: string) => void, reject: (error: Error) => void) => {
      const sock = this.client;
      if (sock === null) {
        reject(new Error('not connected'));
        return;
      }
      const id = 'r' + (++this.requestSeq);
      let done = false;
      let timer = -1;
      this.pending = {
        id: id,
        resolve: (line: string) => {
          if (done) {
            return;
          }
          done = true;
          clearTimeout(timer);
          resolve(line);
        },
        reject: (error: Error) => {
          if (done) {
            return;
          }
          done = true;
          clearTimeout(timer);
          reject(error);
        }
      };
      timer = setTimeout(() => {
        if (done) {
          return;
        }
        done = true;
        if (this.pending !== null && this.pending.id === id) {
          this.pending = null;
        }
        reject(new Error('timeout'));
      }, timeoutMs);
      try {
        const encoded = this.encoder.encodeInto(id + ' ' + command + '\n');
        const exact = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + encoded.byteLength);
        sock.send({ data: exact, encoding: 'utf-8' }).catch((error: Error) => {
          if (done) {
            return;
          }
          done = true;
          clearTimeout(timer);
          if (this.pending !== null && this.pending.id === id) {
            this.pending = null;
          }
          reject(error);
        });
      } catch (error) {
        done = true;
        clearTimeout(timer);
        this.pending = null;
        reject(error as Error);
      }
    });
  }
}
