import core from 'libymeshcore.so';

/** Rust 内核通过 NAPI 返回的状态（与 rust-core/src/lib.rs 的 CoreStatus 对应）。 */
export interface CoreNode {
  id: string;
  hostname: string;
  dnsName: string;
  ipv4: string;
  ipv6: string;
  online: boolean;
  lastSeen: string;
  keyExpiry: string;
  tailnet: string;
  latencyMs: number;
}

export interface CoreStatus {
  phase: string;
  authUrl: string;
  error: string;
  ipv4: string;
  hostname: string;
  tailnet: string;
  loginName: string;
  displayName: string;
  avatarUrl: string;
  selfNode: CoreNode | null;
  peers: CoreNode[];
  /** true 表示当前 authorized 来自上次会话的缓存预载，尚未经控制面确认。 */
  cached: boolean;
}

function emptyStatus(): CoreStatus {
  return {
    phase: 'idle',
    authUrl: '',
    error: '',
    ipv4: '',
    hostname: '',
    tailnet: '',
    loginName: '',
    displayName: '',
    avatarUrl: '',
    selfNode: null,
    peers: [],
    cached: false
  };
}

function normalizeStatus(raw: CoreStatus): CoreStatus {
  if (raw.cached === undefined) {
    raw.cached = false;
  }
  if (raw.peers === undefined || raw.peers === null) {
    raw.peers = [];
  }
  if (raw.selfNode === undefined) {
    raw.selfNode = null;
  }
  return raw;
}

/** 真实内核的 ArkTS 侧薄封装：只转发调用，不做业务判断。 */
export class NativeCore {
  static version(): string {
    try {
      return core.version();
    } catch (error) {
      return '';
    }
  }

  /** authKey 为空串表示浏览器授权（必须以 tskey- 开头的密钥由内核校验）；hostname 为空串使用内核默认主机名。 */
  static loginStart(dataDir: string, authKey: string, hostname: string): void {
    core.loginStart(dataDir, authKey, hostname);
  }

  /** 全预热：启动内核与控制面连接能力但不建 TUN，空闲时保持离线。 */
  static warmStart(dataDir: string, hostname: string): void {
    try {
      core.warmStart(dataDir, hostname);
    } catch (error) {
      console.warn('[YMesh] warmStart failed: ' + (error as Error).message);
    }
  }

  /** 卸载 TUN 但保留内核与预热会话；返回 false 表示卸载失败。 */
  static detachTun(): boolean {
    try {
      return core.detachTun() === 1;
    } catch (error) {
      console.warn('[YMesh] detachTun failed: ' + (error as Error).message);
      return false;
    }
  }

  /** 把 TUN fd 挂载到预热中的内核并触发上线；仅在内核确认消费后返回 true。 */
  static attachTun(tunFd: number): boolean {
    try {
      return core.attachTun(tunFd) === 1;
    } catch (error) {
      console.warn('[YMesh] attachTun failed: ' + (error as Error).message);
      return false;
    }
  }

  static readStatusFile(dataDir: string): CoreStatus {
    try {
      const raw = core.readStatusFile(dataDir);
      if (raw.length === 0 || raw === '{}') {
        return emptyStatus();
      }
      return normalizeStatus(JSON.parse(raw) as CoreStatus);
    } catch (error) {
      return emptyStatus();
    }
  }

  static backupIdentity(dataDir: string): boolean {
    try {
      return core.backupIdentity(dataDir) === 1;
    } catch (error) {
      return false;
    }
  }

  static restoreIdentity(dataDir: string): boolean {
    try {
      return core.restoreIdentity(dataDir) === 1;
    } catch (error) {
      return false;
    }
  }

  /** 请求内核立即刷新一次状态与延迟测量；返回 false 表示内核未运行。 */
  static refreshNow(): boolean {
    try {
      return core.refreshNow() === 1;
    } catch (error) {
      return false;
    }
  }

  static status(): CoreStatus {
    try {
      const raw = core.status();
      if (raw.length === 0) {
        return emptyStatus();
      }
      return normalizeStatus(JSON.parse(raw) as CoreStatus);
    } catch (error) {
      const failed = emptyStatus();
      failed.phase = 'error';
      failed.error = 'internal|bridge';
      return failed;
    }
  }

  static stop(): void {
    try {
      core.stop();
    } catch (error) {
      // 内核不可用时保持静默，由上层状态兜底。
    }
  }

  /** 停止内核并等待优雅关闭完成（用于交接/登出/恢复前确保密钥文件不再被写）。 */
  static stopAndWait(): boolean {
    try {
      return core.stopAndWait() === 1;
    } catch (error) {
      return false;
    }
  }

  /** 退出登录：停稳内核并清除本机节点密钥、身份备份与缓存，下次登录重新走授权页。 */
  static logout(dataDir: string): void {
    try {
      core.logout(dataDir);
    } catch (error) {
      // 同上。
    }
  }
}
