export enum ConnectionState {
  Disconnected = 0,
  Connecting = 1,
  Connected = 2,
  /** 正在断开/清理：在扩展确认卸载并销毁前不能显示为已断开或已连接。 */
  Disconnecting = 3
}

export enum LoginStage {
  SignedOut = 0,
  AwaitingBrowser = 1,
  SignedIn = 2
}

export enum DeviceKind {
  Nas = 0,
  Phone = 1,
  Tablet = 2,
  Computer = 3
}

/** 设备在线三态：上游 Unknown 不能当作离线，未知状态不允许删除设备。 */
export enum DevicePresence {
  Unknown = 0,
  Online = 1,
  Offline = 2
}

export interface MeshDevice {
  /** 展示/列表定位用 ID（可能是上游稳定 ID，也可能是本机/回退标识）。 */
  id: string;
  /** 真实稳定服务端设备 ID；仅来自控制面 netmap，缺失时为空串（不可用于删除）。 */
  stableId: string;
  name: string;
  platform: string;
  kind: DeviceKind;
  ip: string;
  dnsName: string;
  /** 保留旧字段供兼容展示：仅在明确在线时为 true。 */
  online: boolean;
  /** 在线 / 离线 / 未知三态。 */
  presence: DevicePresence;
  /** 是否来自本地磁盘缓存（旧缓存只可展示，不能授权删除）。 */
  fromCache: boolean;
  /** 最近一次权威同步时间（Unix 毫秒）；缓存来自缓存写入时间。 */
  syncedAt: number;
  latencyMs: number;
  lastSeen: string;
  keyExpiry: string;
  /** 是否为当前本机节点（来自 tailnet 自身节点信息）。 */
  isSelf?: boolean;
}

export interface MeshAccount {
  loginName: string;
  displayName: string;
  avatarUrl: string;
  tailnet: string;
  loginMethod: string;
}

export interface SignInOutcome {
  ok: boolean;
  /** 失败时为错误码（empty / format / rejected / network / failed），由界面映射成当前语言的文案。 */
  message: string;
}

/** UI 只读取这一份快照（始终是副本，监听者无法篡改内部状态）。 */
export interface MeshSnapshot {
  initialized: boolean;
  loginStage: LoginStage;
  connection: ConnectionState;
  account: MeshAccount | null;
  devices: MeshDevice[];
  authUrl: string;
  /** 连接中且展示的是上次缓存的会话（尚未经控制面确认在线）。 */
  connectionCached: boolean;
  /** 已连接但控制面暂时不可达：保留本机数据通道，标记状态陈旧。 */
  connectionStale: boolean;
  /** 无窗口可弹 toast 时的应用内错误状态码（空串表示无错误）。 */
  connectionError: string;
  autoReconnect: boolean;
  backgroundKeepAlive: boolean;
  coreLabel: string;
  appearance: string;
  language: string;
  /** 登录页错误码：session_expired / network / authkey_rejected / cleanup_pending 等，空串表示无错误。 */
  loginError: string;
  /** 是否已配置并绑定当前账户的 Tailscale 管理 API 凭据（用于删除离线设备）。 */
  apiConfigured: boolean;
  /** 凭据状态说明码（如 binding_required / migration_failed），空串表示正常。 */
  apiIssue: string;
  /** 本机是否存有管理凭据（可能因归属不匹配/待重新绑定而尚未启用），用于提供清除入口。 */
  apiStored: boolean;
  /** 退出清理尚未确认完成：阻止旧会话复活并提供继续清理入口。 */
  cleanupPending: boolean;
}

export function initialSnapshot(): MeshSnapshot {
  return {
    initialized: false,
    loginStage: LoginStage.SignedOut,
    connection: ConnectionState.Disconnected,
    account: null,
    devices: [],
    authUrl: '',
    connectionCached: false,
    connectionStale: false,
    connectionError: '',
    autoReconnect: true,
    backgroundKeepAlive: true,
    coreLabel: 'tailscale-rs',
    appearance: 'system',
    language: 'system',
    loginError: '',
    apiConfigured: false,
    apiIssue: '',
    apiStored: false,
    cleanupPending: false
  };
}

export function copySnapshot(source: MeshSnapshot): MeshSnapshot {
  const devices: MeshDevice[] = [];
  for (let i = 0; i < source.devices.length; i++) {
    const d = source.devices[i];
    devices.push({
      id: d.id,
      stableId: d.stableId,
      name: d.name,
      platform: d.platform,
      kind: d.kind,
      ip: d.ip,
      dnsName: d.dnsName,
      online: d.online,
      presence: d.presence,
      fromCache: d.fromCache,
      syncedAt: d.syncedAt,
      latencyMs: d.latencyMs,
      lastSeen: d.lastSeen,
      keyExpiry: d.keyExpiry,
      isSelf: d.isSelf === true
    });
  }
  return {
    initialized: source.initialized,
    loginStage: source.loginStage,
    connection: source.connection,
    account: source.account,
    devices: devices,
    authUrl: source.authUrl,
    connectionCached: source.connectionCached,
    connectionStale: source.connectionStale,
    connectionError: source.connectionError,
    autoReconnect: source.autoReconnect,
    backgroundKeepAlive: source.backgroundKeepAlive,
    coreLabel: source.coreLabel,
    appearance: source.appearance,
    language: source.language,
    loginError: source.loginError,
    apiConfigured: source.apiConfigured,
    apiIssue: source.apiIssue,
    apiStored: source.apiStored,
    cleanupPending: source.cleanupPending
  };
}
