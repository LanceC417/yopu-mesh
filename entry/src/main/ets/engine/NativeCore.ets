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
    peers: []
  };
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

  /** authKey 为空串表示浏览器授权；hostname 为空串使用内核默认主机名。 */
  static loginStart(dataDir: string, authKey: string, hostname: string): void {
    core.loginStart(dataDir, authKey, hostname);
  }

  static loginStartTun(dataDir: string, authKey: string, hostname: string, tunFd: number): void {
    core.loginStartTun(dataDir, authKey, hostname, tunFd);
  }

  /** 半预热：启动内核但不建 TUN、不注册控制面。 */
  static warmStart(dataDir: string, hostname: string): void {
    try {
      core.warmStart(dataDir, hostname);
    } catch (error) {
      console.warn('[YMesh] warmStart failed: ' + (error as Error).message);
    }
  }

  /** 卸载 TUN 但保留内核与预热状态。 */
  static detachTun(): boolean {
    try {
      return core.detachTun() === 1;
    } catch (error) {
      console.warn('[YMesh] detachTun failed: ' + (error as Error).message);
      return false;
    }
  }

  /** 把 TUN fd 挂载到预热中的内核并触发注册。 */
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
      return JSON.parse(raw) as CoreStatus;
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

  static clearStatusFile(dataDir: string): void {
    try {
      core.clearStatusFile(dataDir);
    } catch (error) {
      // 忽略清理失败。
    }
  }

  static status(): CoreStatus {
    try {
      const raw = core.status();
      if (raw.length === 0) {
        return emptyStatus();
      }
      return JSON.parse(raw) as CoreStatus;
    } catch (error) {
      const failed = emptyStatus();
      failed.phase = 'error';
      failed.error = 'bridge';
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

  /** 退出登录：停止内核并清除本机节点密钥，下次登录重新走授权页。 */
  static logout(dataDir: string): void {
    try {
      core.logout(dataDir);
    } catch (error) {
      // 同上。
    }
  }
}
