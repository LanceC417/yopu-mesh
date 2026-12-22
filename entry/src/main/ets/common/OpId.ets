let opSeq: number = 0;
let processNonce: string = '';

function ensureNonce(): string {
  if (processNonce.length === 0) {
    const a = Math.floor(Math.random() * 0xffffffff).toString(36);
    const b = Math.floor(Math.random() * 0xffffffff).toString(36);
    processNonce = (a + b).padEnd(12, '0').substring(0, 12);
  }
  return processNonce;
}

/**
 * 生成一次连接意图/操作的唯一标识：`<进程随机段>-<进程内序号>-<毫秒时间base36>`。
 * 时间戳只用于区分操作，跨进程由 inspect 交接，进程内按序号排序。
 */
export function newOperationId(kind: string): string {
  const nonce = ensureNonce();
  const seq = ++opSeq;
  const ts = Date.now().toString(36);
  const prefix = kind.length > 0 ? kind.substring(0, 8) + '.' : '';
  return `${prefix}${nonce}-${seq}-${ts}`;
}

/** 系统类请求（ping/refresh）使用的固定安全标识，不参与连接意图排序。 */
export function systemOperationId(): string {
  return ensureNonce() + '-0-0';
}

export interface ParsedOperationId {
  nonce: string;
  seq: number;
  ts: number;
}

export function parseOperationId(id: string): ParsedOperationId | null {
  if (id.length < 5 || id.length > 64) {
    return null;
  }
  const parts: string[] = id.split('-');
  if (parts.length !== 3) {
    return null;
  }
  // 角色前缀（connect./disc.）只用于可读性，不能参与进程 nonce 比较。
  let nonce = parts[0];
  const dot = nonce.indexOf('.');
  if (dot >= 0) {
    nonce = nonce.substring(dot + 1);
  }
  if (nonce.length < 4) {
    return null;
  }
  const seq = Number(parts[1]);
  const ts = parseInt(parts[2], 36);
  if (!Number.isFinite(seq) || !Number.isFinite(ts) || seq < 0 || ts <= 0) {
    return null;
  }
  return { nonce: nonce, seq: seq, ts: ts };
}

export function isSafeIdText(id: string, maxLen: number): boolean {
  if (id.length < 1 || id.length > maxLen) {
    return false;
  }
  for (let i = 0; i < id.length; i++) {
    const code = id.charCodeAt(i);
    const ok = (code >= 48 && code <= 57) || (code >= 65 && code <= 90) ||
      (code >= 97 && code <= 122) || code === 45 || code === 46 || code === 95;
    if (!ok) {
      return false;
    }
  }
  return true;
}
