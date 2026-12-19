export enum ConnectionState {
  Disconnected = 0,
  Connecting = 1,
  Connected = 2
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

export interface MeshDevice {
  id: string;
  name: string;
  platform: string;
  kind: DeviceKind;
  ip: string;
  dnsName: string;
  online: boolean;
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
  autoReconnect: boolean;
  backgroundKeepAlive: boolean;
  coreLabel: string;
  appearance: string;
  language: string;
  /** 登录页错误码：session_expired / network / authkey_rejected 等，空串表示无错误。 */
  loginError: string;
  /** 是否已配置 Tailscale 管理 API 凭据（用于删除离线设备）。 */
  apiConfigured: boolean;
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
    autoReconnect: true,
    backgroundKeepAlive: true,
    coreLabel: 'tailscale-rs',
    appearance: 'system',
    language: 'system',
    loginError: '',
    apiConfigured: false
  };
}

export function copySnapshot(source: MeshSnapshot): MeshSnapshot {
  return {
    initialized: source.initialized,
    loginStage: source.loginStage,
    connection: source.connection,
    account: source.account,
    devices: source.devices.slice(),
    authUrl: source.authUrl,
    connectionCached: source.connectionCached,
    autoReconnect: source.autoReconnect,
    backgroundKeepAlive: source.backgroundKeepAlive,
    coreLabel: source.coreLabel,
    appearance: source.appearance,
    language: source.language,
    loginError: source.loginError,
    apiConfigured: source.apiConfigured
  };
}
