import core from 'libymeshcore.so';

/** Rust 内核通过 NAPI 返回的状态（与 rust-core/src/lib.rs 的 CoreStatus 对应）。 */
export interface CoreNode {
  id: string;
  hostname: string;
  dnsName: string;
  ipv4: string;
  ipv6: string;
  /** online / offline / unknown 三态（旧字段 online 已移除）。 */
  status: string;
  lastSeen: string;
  keyExpiry: string;
  tailnet: string;
  latencyMs: number;
}

interface ConnectTiming {
  registrationMs: number;
  streamOpenMs: number;
  firstMapMs: number;
  queryMs: number | null;
}

export interface CoreStatus {
  connectTiming?: ConnectTiming;
  phase: string;
  authUrl: string;
  error: string;
  ipv4: string;
  hostname: string;
  tailnet: string;
  profileVerified: boolean;
  loginName: string;
  displayName: string;
  avatarUrl: string;
  selfNode: CoreNode | null;
  peers: CoreNode[];
  /** true 表示当前 authorized 来自上次会话的缓存预载，尚未经控制面确认。 */
  cached: boolean;
  /** 当前挂载的 TUN 会话标识（与连接操作标识一致）；未挂载时为空。 */
  session: string;
  /** 当前是否有活动 TUN 挂载。 */
  attached: boolean;
  /** 控制面暂时不可达但本机数据通道仍在。 */
  stale: boolean;
  /** 最后一次经控制面新鲜确认的时间戳（Unix 毫秒）。 */
  updatedAtMs: number;
  /** 内核状态发布心跳（Unix 毫秒）：区分核心循环存活与控制面同步新鲜度。 */
  heartbeatMs: number;
  /** 对端列表最后一次成功同步的时间戳（Unix 毫秒）；对端查询失败时保留旧值。 */
  peersSyncedAtMs: number;
}

function emptyStatus(): CoreStatus {
  return {
    phase: 'idle',
    authUrl: '',
    error: '',
    ipv4: '',
    hostname: '',
    tailnet: '',
    profileVerified: false,
    loginName: '',
    displayName: '',
    avatarUrl: '',
    selfNode: null,
    peers: [],
    cached: false,
    session: '',
    attached: false,
    stale: false,
    updatedAtMs: 0,
    heartbeatMs: 0,
    peersSyncedAtMs: 0
  };
}

function normalizeNode(raw: CoreNode): CoreNode {
  return {
    id: raw.id !== undefined ? String(raw.id) : '',
    hostname: raw.hostname !== undefined ? String(raw.hostname) : '',
    dnsName: raw.dnsName !== undefined ? String(raw.dnsName) : '',
    ipv4: raw.ipv4 !== undefined ? String(raw.ipv4) : '',
    ipv6: raw.ipv6 !== undefined ? String(raw.ipv6) : '',
    status: raw.status !== undefined ? String(raw.status) : 'unknown',
    lastSeen: raw.lastSeen !== undefined ? String(raw.lastSeen) : '',
    keyExpiry: raw.keyExpiry !== undefined ? String(raw.keyExpiry) : '',
    tailnet: raw.tailnet !== undefined ? String(raw.tailnet) : '',
    latencyMs: typeof raw.latencyMs === 'number' ? raw.latencyMs : -1
  };
}

function normalizeStatus(raw: CoreStatus): CoreStatus {
  const status: CoreStatus = emptyStatus();
  if (raw === null || raw === undefined) {
    return status;
  }
  const timing = raw.connectTiming;
  if (timing !== undefined && timing !== null && typeof timing.registrationMs === 'number' &&
    typeof timing.streamOpenMs === 'number' && typeof timing.firstMapMs === 'number' &&
    (timing.queryMs === null || typeof timing.queryMs === 'number')) {
    status.connectTiming = timing;
  }
  status.phase = raw.phase !== undefined ? String(raw.phase) : '';
  status.authUrl = raw.authUrl !== undefined ? String(raw.authUrl) : '';
  status.error = raw.error !== undefined ? String(raw.error) : '';
  status.ipv4 = raw.ipv4 !== undefined ? String(raw.ipv4) : '';
  status.hostname = raw.hostname !== undefined ? String(raw.hostname) : '';
  status.tailnet = raw.tailnet !== undefined ? String(raw.tailnet) : '';
  status.profileVerified = raw.profileVerified === true;
  status.loginName = raw.loginName !== undefined ? String(raw.loginName) : '';
  status.displayName = raw.displayName !== undefined ? String(raw.displayName) : '';
  status.avatarUrl = raw.avatarUrl !== undefined ? String(raw.avatarUrl) : '';
  status.selfNode = raw.selfNode !== undefined && raw.selfNode !== null ? normalizeNode(raw.selfNode) : null;
  status.peers = [];
  if (raw.peers !== undefined && raw.peers !== null) {
    for (let i = 0; i < raw.peers.length; i++) {
      status.peers.push(normalizeNode(raw.peers[i]));
    }
  }
  status.cached = raw.cached === true;
  status.session = raw.session !== undefined ? String(raw.session) : '';
  status.attached = raw.attached === true;
  status.stale = raw.stale === true;
  status.updatedAtMs = typeof raw.updatedAtMs === 'number' ? raw.updatedAtMs : 0;
  status.heartbeatMs = typeof raw.heartbeatMs === 'number' ? raw.heartbeatMs : 0;
  status.peersSyncedAtMs = typeof raw.peersSyncedAtMs === 'number' ? raw.peersSyncedAtMs : 0;
  return status;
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

  // 启动与停止必须按发起顺序执行，防止线程池中的旧启动在取消之后才开始。
  private static lifecycle: Promise<boolean> | null = null;
  private static starting: number = 0;
  private static startFailed: boolean = false;

  private static serialize(work: () => Promise<number>): Promise<boolean> {
    const execute = async (): Promise<boolean> => {
      try {
        return await work() === 1;
      } catch (error) {
        return false;
      }
    };
    const previous = NativeCore.lifecycle;
    const task = previous === null ? execute() : previous.then(execute);
    NativeCore.lifecycle = task;
    return task.then((ok: boolean): boolean => {
      if (NativeCore.lifecycle === task) {
        NativeCore.lifecycle = null;
      }
      return ok;
    });
  }

  private static start(work: () => Promise<number>): Promise<void> {
    NativeCore.starting++;
    return NativeCore.serialize(work).then((ok: boolean): void => {
      NativeCore.starting--;
      NativeCore.startFailed = !ok;
    });
  }

  static loginStart(dataDir: string, authKey: string, hostname: string): void {
    void NativeCore.start(() => core.loginStartAsync(dataDir, authKey, hostname));
  }

  static warmStart(dataDir: string, hostname: string): Promise<void> {
    return NativeCore.start(() => core.warmStartAsync(dataDir, hostname));
  }

  /** 卸载 TUN 但保留内核与预热会话；返回 false 表示卸载失败。 */
  static async detachTunAsync(): Promise<boolean> {
    try {
      return await core.detachTunAsync() === 1;
    } catch (error) {
      console.warn('[YMesh] detachTun failed');
      return false;
    }
  }

  /** 把 TUN fd 挂载到预热中的内核并绑定本次会话标识；仅在内核确认消费后返回 true。 */
  static async attachTunAsync(tunFd: number, sessionId: string): Promise<boolean> {
    try {
      return await core.attachTunAsync(tunFd, sessionId) === 1;
    } catch (error) {
      console.warn('[YMesh] attachTun failed');
      return false;
    }
  }

  static identityStatus(dataDir: string): CoreStatus {
    return normalizeStatus(JSON.parse(core.identityStatus(dataDir)) as CoreStatus);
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
      if (NativeCore.starting > 0 || NativeCore.startFailed) {
        const pending = emptyStatus();
        pending.phase = NativeCore.starting > 0 ? 'starting' : 'error';
        pending.error = pending.phase === 'error' ? 'internal|bridge' : '';
        return pending;
      }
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
    void NativeCore.stopAndWaitAsync();
  }

  static stopAndWaitAsync(): Promise<boolean> {
    return NativeCore.serialize(() => core.stopAndWaitAsync());
  }

  /** 退出登录：停稳内核并逐项清理节点密钥、身份备份、缓存与临时副本；返回是否全部清理成功。 */
  static logout(dataDir: string): boolean {
    try {
      return core.logout(dataDir) === 1;
    } catch (error) {
      return false;
    }
  }

  static backupIdentityAsync(dataDir: string): Promise<boolean> {
    return NativeCore.serialize(() => core.backupIdentityAsync(dataDir));
  }

  static restoreIdentityAsync(dataDir: string): Promise<boolean> {
    return NativeCore.serialize(() => core.restoreIdentityAsync(dataDir));
  }

  static logoutAsync(dataDir: string, forgetIdentity: boolean = false): Promise<boolean> {
    return NativeCore.serialize(() => forgetIdentity ? core.forgetIdentityAsync(dataDir) : core.logoutAsync(dataDir));
  }
}
