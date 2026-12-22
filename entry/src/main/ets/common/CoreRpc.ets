import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { isSafeIdText, systemOperationId } from './OpId';

interface PendingReply {
  id: string;
  resolve: (line: string) => void;
  reject: (error: Error) => void;
}

const MAX_BUFFER_CHARS: number = 8192;

export interface RpcRequestOptions {
  /** 连接意图/操作标识；ping/refresh 等系统请求使用安全固定标识。 */
  opId?: string;
  /** 发送前再次核对操作仍为当前操作；否则直接 reject('superseded')，不占用队列或发出命令。 */
  isCurrent?: () => boolean;
}

/**
 * UI 进程侧访问 VPN 扩展进程本地 socket 的轻量客户端（UTF-8 按 LF 分帧）。
 * 每个请求带唯一请求 ID 与操作标识；多个在途请求按请求 ID 匹配回复，旧请求的迟到回复不会冒充新请求结果。
 * 不维护阻塞式的长串行链：取消/断开等高优先级命令必须能立即送达扩展以作废旧操作。
 */
export class CoreRpc {
  private static instance: CoreRpc | null = null;
  private client: socket.LocalSocket | null = null;
  private buffer: string = '';
  private pending: Map<string, PendingReply> = new Map();
  private requestSeq: number = 0;
  private connectPromise: Promise<void> | null = null;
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
    if (this.connectPromise !== null) {
      return this.connectPromise;
    }
    const task = this.doConnect(filesDir);
    this.connectPromise = task;
    try {
      await task;
    } finally {
      if (this.connectPromise === task) {
        this.connectPromise = null;
      }
    }
  }

  private async doConnect(filesDir: string): Promise<void> {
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
    if (this.client !== null) {
      // 并发连接已成功，关闭本次多余 socket。
      try {
        await sock.close();
      } catch (closeError) {
        // 忽略。
      }
      return;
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
        this.failAllPending(new Error('socket closed'));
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
      this.failAllPending(new Error('protocol'));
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
    const space = line.indexOf(' ');
    if (space <= 0) {
      return;
    }
    const id = line.substring(0, space);
    const pending = this.pending.get(id);
    if (pending === undefined) {
      // 超时/已取消请求的迟到回复：丢弃。
      return;
    }
    this.pending.delete(id);
    pending.resolve(line.substring(space + 1));
  }

  private failAllPending(error: Error): void {
    const entries: Array<PendingReply> = [];
    this.pending.forEach((item: PendingReply) => {
      entries.push(item);
    });
    this.pending.clear();
    for (let i = 0; i < entries.length; i++) {
      entries[i].reject(error);
    }
  }

  async close(): Promise<void> {
    const sock = this.client;
    this.client = null;
    this.buffer = '';
    this.failAllPending(new Error('socket closed'));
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

  /**
   * 发送一条命令并等待单行回复（connect / disconnect / release / ping / refresh）。
   * 若提供了 isCurrent 且在发送前已失效，直接拒绝 'superseded'，不发送任何命令。
   */
  request(command: string, timeoutMs: number, options?: RpcRequestOptions): Promise<string> {
    const opId = options !== undefined && options.opId !== undefined && options.opId.length > 0
      ? options.opId : systemOperationId();
    if (!isSafeIdText(opId, 64)) {
      return Promise.reject(new Error('bad op'));
    }
    if (options !== undefined && options.isCurrent !== undefined && !options.isCurrent()) {
      return Promise.reject(new Error('superseded'));
    }
    return this.doRequest(command, timeoutMs, opId);
  }

  private doRequest(command: string, timeoutMs: number, opId: string): Promise<string> {
    return new Promise<string>((resolve: (line: string) => void, reject: (error: Error) => void) => {
      const sock = this.client;
      if (sock === null) {
        reject(new Error('not connected'));
        return;
      }
      const id = 'r' + (++this.requestSeq);
      let done = false;
      let timer = -1;
      const entry: PendingReply = {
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
      this.pending.set(id, entry);
      timer = setTimeout(() => {
        if (done) {
          return;
        }
        done = true;
        if (this.pending.get(id) === entry) {
          this.pending.delete(id);
        }
        reject(new Error('timeout'));
      }, timeoutMs);
      try {
        const encoded = this.encoder.encodeInto(id + ' ' + opId + ' ' + command + '\n');
        const exact = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + encoded.byteLength);
        sock.send({ data: exact, encoding: 'utf-8' }).catch((error: Error) => {
          if (done) {
            return;
          }
          done = true;
          clearTimeout(timer);
          if (this.pending.get(id) === entry) {
            this.pending.delete(id);
          }
          reject(error);
        });
      } catch (error) {
        done = true;
        clearTimeout(timer);
        if (this.pending.get(id) === entry) {
          this.pending.delete(id);
        }
        reject(error as Error);
      }
    });
  }
}
