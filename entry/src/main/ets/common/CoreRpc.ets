import { socket } from '@kit.NetworkKit';

interface PendingReply {
  resolve: (line: string) => void;
  reject: (error: Error) => void;
}

/** UI 进程侧访问 VPN 扩展进程本地 socket 的轻量客户端（单请求串行，回复按 LF 分帧）。 */
export class CoreRpc {
  private static instance: CoreRpc | null = null;
  private client: socket.LocalSocket | null = null;
  private buffer: string = '';
  private pending: PendingReply | null = null;
  private chain: Promise<void> = Promise.resolve();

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
        this.failPending();
      }
    });
  }

  private onData(info: socket.LocalSocketMessageInfo): void {
    const bytes = new Uint8Array(info.message);
    let chunk = '';
    for (let i = 0; i < bytes.length; i++) {
      chunk += String.fromCharCode(bytes[i]);
    }
    this.buffer += chunk;
    const index = this.buffer.indexOf('\n');
    if (index >= 0) {
      const line = this.buffer.substring(0, index).replace('\r', '');
      this.buffer = this.buffer.substring(index + 1);
      const pending = this.pending;
      this.pending = null;
      if (pending !== null) {
        pending.resolve(line);
      }
    }
  }

  private failPending(): void {
    const pending = this.pending;
    this.pending = null;
    if (pending !== null) {
      pending.reject(new Error('socket closed'));
    }
  }

  async close(): Promise<void> {
    const sock = this.client;
    this.client = null;
    this.buffer = '';
    this.failPending();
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

  /** 发送一条命令并等待单行回复（如 connect / disconnect）。 */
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
      let done = false;
      let timer = -1;
      this.pending = {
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
        this.pending = null;
        reject(new Error('timeout'));
      }, timeoutMs);
      const bytes = new Uint8Array(command.length + 1);
      for (let i = 0; i < command.length; i++) {
        bytes[i] = command.charCodeAt(i) & 0xff;
      }
      bytes[command.length] = 0x0a;
      sock.send({ data: bytes.buffer, encoding: 'utf-8' }).catch((error: Error) => {
        if (done) {
          return;
        }
        done = true;
        clearTimeout(timer);
        this.pending = null;
        reject(error);
      });
    });
  }
}
