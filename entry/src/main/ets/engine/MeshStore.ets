import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { deviceInfo } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { window } from '@kit.ArkUI';
import { loadApiSecret, removeApiSecret, saveApiSecret } from '../common/SecureStore';
import { showAppToast } from '../common/Popup';
import { parseAuthUrl, ParsedAuthUrl } from '../common/AuthUrl';
import { isValidHostname, isValidTunAddress } from '../common/VpnParams';
import { isSafeIdText, newOperationId, systemOperationId } from '../common/OpId';
import {
  ConnectionState,
  copySnapshot,
  DeviceKind,
  DevicePresence,
  initialSnapshot,
  LoginStage,
  MeshAccount,
  MeshDevice,
  MeshSnapshot,
  SignInOutcome
} from './MeshTypes';
import { CoreNode, CoreStatus, NativeCore } from './NativeCore';
import { TailscaleApi, QueryOutcome, TokenOutcome, DeleteOutcome, isValidMachineName } from './TailscaleApi';
import { backgroundKeeper } from '../common/BackgroundKeeper';
import { VpnController, VpnStartResult } from '../common/VpnController';
import { CoreRpc } from '../common/CoreRpc';
import {
  APPEARANCE_DARK,
  APPEARANCE_LIGHT,
  APPEARANCE_SYSTEM,
  applyColorMode,
  applyLanguage,
  applySystemBarsForContext,
  LANGUAGE_EN,
  LANGUAGE_SYSTEM,
  LANGUAGE_ZH
} from '../common/Appearance';

const STORE_NAME: string = 'ymesh_store';
const KEY_SIGNED_IN: string = 'signed_in';
const KEY_LOGIN_NAME: string = 'login_name';
const KEY_TAILNET: string = 'tailnet';
const KEY_METHOD: string = 'login_method';
const KEY_AUTO_RECONNECT: string = 'auto_reconnect';
const KEY_KEEP_ALIVE: string = 'keep_alive';
const KEY_APPEARANCE: string = 'appearance';
const KEY_LANGUAGE: string = 'language';
const KEY_SESSION_REAL: string = 'session_real';
const KEY_LAST_ERROR: string = 'last_error';
const KEY_DISPLAY_NAME: string = 'display_name';
const KEY_AVATAR_URL: string = 'avatar_url';
const KEY_API_CLIENT_ID: string = 'api_client_id';
const KEY_API_CLIENT_SECRET: string = 'api_client_secret';
const KEY_API_PENDING: string = 'api_update_pending';
const KEY_API_BINDING: string = 'api_binding';
const KEY_CLEANUP_PENDING: string = 'cleanup_pending';
const KEY_TUN_ADDRESS: string = 'tun_address';
const KEY_TUN_ADDRESS_OWNER: string = 'tun_address_owner';
const KEY_TUN_ADDRESS_NODE: string = 'tun_address_node';
const KEY_TUN_HOSTNAME: string = 'tun_hostname';
const KEY_DEVICE_CACHE: string = 'device_cache';
const KEY_DEVICE_CACHE_OWNER: string = 'device_cache_owner';
const KEY_DEVICE_CACHE_AT: string = 'device_cache_at';
const DEFAULT_HOSTNAME: string = 'ymesh';
const LEGACY_HOSTNAME: string = 'ymesh';

const POLL_INTERVAL_MS: number = 250;
const AUTH_KEY_TIMEOUT_MS: number = 30000;
const AUTH_TOTAL_TIMEOUT_MS: number = 10 * 60 * 1000;
const CONNECT_TOTAL_TIMEOUT_MS: number = 30000;
const CONNECT_RPC_TIMEOUT_MS: number = 25000;
const DISCONNECT_RPC_TIMEOUT_MS: number = 15000;
const RELEASE_RPC_TIMEOUT_MS: number = 15000;
const STATUS_CONFIRM_TIMEOUT_MS: number = 15000;
const STATUS_FRESH_MS: number = 15000;
const HEARTBEAT_MAX_AGE_MS: number = 8000;
const ATTACH_AUTH_GRACE_MS: number = 15000;
const VERIFY_WAIT_MAX_MS: number = 3500;
const VERIFY_STEP_MS: number = 400;
const DEVICE_CACHE_TTL_MS: number = 7 * 24 * 60 * 60 * 1000;
const DEVICE_SYNC_FRESH_MS: number = 20000;
const RETRY_BASE_MS: number = 2500;
const RETRY_MAX_MS: number = 30000;
const RETRY_MAX_ATTEMPTS: number = 8;
const BACKGROUND_RETRY_MS: number = 3000;
const WARM_RELEASE_RETRY_MS: number = 3000;
const NETWORK_DEBOUNCE_MS: number = 900;

interface CredentialRecord {
  clientId: string;
  secret: string;
  binding: string;
  stored: boolean;
  issue: string;
  usable: boolean;
}

interface CredentialDecision {
  configured: boolean;
  issue: string;
  stored: boolean;
  clientId: string;
  secret: string;
  binding: string;
}

interface ActiveExtensionSession {
  opId: string;
  address: string;
  hostname: string;
}

function prefBool(value: boolean | string | number | undefined | null, fallback: boolean): boolean {
  if (typeof value === 'boolean') {
    return value;
  }
  if (typeof value === 'string') {
    if (value === 'true' || value === '1') {
      return true;
    }
    if (value === 'false' || value === '0' || value.length === 0) {
      return false;
    }
    return fallback;
  }
  if (typeof value === 'number') {
    return value !== 0;
  }
  return fallback;
}

function normalizeAppearance(value: string): string {
  if (value === APPEARANCE_LIGHT || value === APPEARANCE_DARK) {
    return value;
  }
  return APPEARANCE_SYSTEM;
}

function normalizeLanguage(value: string): string {
  if (value === LANGUAGE_ZH || value === LANGUAGE_EN) {
    return value;
  }
  return LANGUAGE_SYSTEM;
}

function presenceFromCoreStatus(status: string): DevicePresence {
  if (status === 'online') {
    return DevicePresence.Online;
  }
  if (status === 'offline') {
    return DevicePresence.Offline;
  }
  return DevicePresence.Unknown;
}

/**
 * YMesh 状态中心：登录、连接、设备列表与偏好统一从这里读取。
 * 真实内核由 rust-core（tailscale-rs）经 NAPI 提供，界面只依赖 MeshSnapshot。
 * 连接完成必须同时满足：当前操作的扩展 ACK、状态文件新鲜且属于本会话、已挂载且已授权；
 * 缓存预载、旧文件、旧会话与 ping 均不能作为已连接依据。
 */
export class MeshStore {
  private static instance: MeshStore | undefined = undefined;

  static getInstance(): MeshStore {
    if (MeshStore.instance === undefined) {
      MeshStore.instance = new MeshStore();
    }
    return MeshStore.instance;
  }

  private state: MeshSnapshot = initialSnapshot();
  private listeners: Array<(snapshot: MeshSnapshot) => void> = [];
  private prefs: preferences.Preferences | undefined = undefined;
  private abilityContext: common.UIAbilityContext | undefined = undefined;
  private initPromise: Promise<void> | undefined = undefined;
  private coreGeneration: number = 0;
  private pollTimer: number = -1;
  private pollRunId: number = -1;
  private pollMode: string = '';
  private pollOpId: string = '';
  private openedAuthUrl: string = '';
  private pendingLoginMethod: string = 'browser';
  private authDeadline: number = 0;
  private appInBackground: boolean = false;
  private pendingLoginConnect: boolean = false;
  private cachedHostname: string = '';
  private tunAddress: string = '';
  private tunAddressOwner: string = '';
  private tunAddressNode: string = '';
  private tunHostname: string = '';
  private warmStarted: boolean = false;
  private warmReleasePromise: Promise<boolean> | null = null;
  private warmReleasePending: boolean = false;
  private warmReleaseTimer: number = -1;
  private desiredConnected: boolean = false;
  private retryTimer: number = -1;
  private retryAttempt: number = 0;
  private networkTimer: number = -1;
  private backgroundRetryTimer: number = -1;
  private backgroundTaskSuppressed: boolean = false;
  private netConn: connection.NetConnection | undefined = undefined;
  private lastPhase: string = '';

  private activeOpId: string = '';
  private connectAckOpId: string = '';
  private connectStartedAt: number = 0;
  private connectAckAt: number = 0;
  private confirmDeadline: number = 0;
  private intentSeq: number = 0;
  private connectionMayExist: boolean = false;
  private cleanupPromise: Promise<void> | null = null;
  private disconnectRunning: boolean = false;
  private verifying: boolean = false;
  private authorizingSince: number = 0;
  private lastAuthoritativeSyncAt: number = 0;
  private lastAppliedUpdatedAt: number = 0;
  private accountVerified: boolean = false;
  private verifiedAccountKey: string = '';
  private sessionEpoch: number = 0;
  private uiCoreOwned: boolean = false;
  private accountConfirmSeq: number = 0;
  private credentialRevision: number = 0;
  private deviceOperations: Map<string, string> = new Map();
  private deviceOperationSeq: number = 0;

  private apiClientId: string = '';
  private apiClientSecret: string = '';
  private apiBindingKey: string = '';
  private apiStored: boolean = false;

  private cleanupPending: boolean = false;
  private identityBusy: boolean = false;
  private identityQueue: Array<() => void> = [];
  private sessionQueue: Promise<void> = Promise.resolve();
  private addressQueue: Promise<void> = Promise.resolve();
  private credentialQueue: Promise<void> = Promise.resolve();

  getSnapshot(): MeshSnapshot {
    return copySnapshot(this.state);
  }

  subscribe(listener: (snapshot: MeshSnapshot) => void): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unsubscribe(listener: (snapshot: MeshSnapshot) => void): void {
    const index = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  init(context: common.UIAbilityContext): Promise<void> {
    this.abilityContext = context;
    backgroundKeeper.setOnSystemCancel(() => {
      // 系统明确取消连续任务后暂停自动重申请，待生命周期/连接状态变化后再恢复。
      this.backgroundTaskSuppressed = true;
    });
    backgroundKeeper.bind(context);
    this.registerNetworkListener();
    if (this.initPromise === undefined) {
      this.initPromise = this.load(context);
    }
    return this.initPromise;
  }

  markInitialized(): void {
    if (!this.state.initialized) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.initialized = true;
      });
    }
  }

  private mutate(change: (draft: MeshSnapshot) => void): void {
    const next = copySnapshot(this.state);
    change(next);
    this.state = next;
    const target = this.listeners.slice();
    for (let i = 0; i < target.length; i++) {
      try {
        target[i](copySnapshot(next));
      } catch (error) {
        // 监听者异常不能破坏状态中心。
      }
    }
    this.syncBackgroundTask();
  }

  private async load(context: common.UIAbilityContext): Promise<void> {
    const started = Date.now();
    try {
      this.prefs = await preferences.getPreferences(context, { name: STORE_NAME });
      const autoReconnect = prefBool(await this.prefs.get(KEY_AUTO_RECONNECT, true) as boolean, true);
      const keepAlive = prefBool(await this.prefs.get(KEY_KEEP_ALIVE, true) as boolean, true);
      const signedIn = prefBool(await this.prefs.get(KEY_SIGNED_IN, false) as boolean, false);
      const realSession = prefBool(await this.prefs.get(KEY_SESSION_REAL, false) as boolean, false);
      const loginName = String(await this.prefs.get(KEY_LOGIN_NAME, ''));
      const displayName = String(await this.prefs.get(KEY_DISPLAY_NAME, ''));
      const avatarUrl = String(await this.prefs.get(KEY_AVATAR_URL, ''));
      const tailnet = String(await this.prefs.get(KEY_TAILNET, ''));
      const cacheOwner = String(await this.prefs.get(KEY_DEVICE_CACHE_OWNER, ''));
      const cacheRaw = String(await this.prefs.get(KEY_DEVICE_CACHE, ''));
      const cacheAt = Number(await this.prefs.get(KEY_DEVICE_CACHE_AT, 0));
      const identity = NativeCore.identityStatus(context.filesDir);
      const hasIdentity = identity.phase === 'valid' || identity.phase === 'recovery';
      const cleanupPending = identity.phase === 'cleanup' || prefBool(await this.prefs.get(KEY_CLEANUP_PENDING, false) as boolean, false);
      this.cleanupPending = cleanupPending;
      const cacheFresh = cacheAt > 0 && Date.now() - cacheAt <= DEVICE_CACHE_TTL_MS;
      let cachedDevices: MeshDevice[] = [];
      if (signedIn && realSession && loginName.length > 0 && cacheFresh &&
        cacheOwner === loginName + '|' + tailnet && cacheRaw.length > 0) {
        cachedDevices = this.parseCachedDevices(cacheRaw, cacheAt);
      }
      let rawAddress = String(await this.prefs.get(KEY_TUN_ADDRESS, ''));
      const rawAddressOwner = String(await this.prefs.get(KEY_TUN_ADDRESS_OWNER, ''));
      const rawAddressNode = String(await this.prefs.get(KEY_TUN_ADDRESS_NODE, ''));
      const loadAccountKey = loginName.length > 0 && tailnet.length > 0 ? loginName + '|' + tailnet : '';
      const addressOwned = identity.phase === 'valid' && identity.profileVerified &&
        identity.loginName === loginName && identity.tailnet === tailnet && identity.ipv4 === rawAddress &&
        identity.selfNode !== null && identity.selfNode.id === rawAddressNode && identity.selfNode.ipv4 === rawAddress &&
        isValidTunAddress(rawAddress) && loadAccountKey.length > 0 &&
        rawAddressOwner === loadAccountKey && rawAddressNode.length > 0 && isSafeIdText(rawAddressNode, 128);
      this.tunAddress = addressOwned ? rawAddress : '';
      this.tunAddressOwner = addressOwned ? rawAddressOwner : '';
      this.tunAddressNode = addressOwned ? rawAddressNode : '';
      let rawHost = String(await this.prefs.get(KEY_TUN_HOSTNAME, ''));
      this.tunHostname = isValidHostname(rawHost) ? rawHost : '';
      const method = String(await this.prefs.get(KEY_METHOD, 'browser'));
      const appearance = normalizeAppearance(String(await this.prefs.get(KEY_APPEARANCE, APPEARANCE_SYSTEM)));
      const language = normalizeLanguage(String(await this.prefs.get(KEY_LANGUAGE, LANGUAGE_SYSTEM)));

      const credentialRecord = await this.loadCredentialRecord();
      const credentialDecision = this.computeCredentialDecision(credentialRecord, '');
      this.storeCredentialMemory(credentialDecision);

      const appContext = context.getApplicationContext();
      applyColorMode(appContext, appearance);
      applyLanguage(appContext, language);
      applySystemBarsForContext(context, appearance);

      if (cleanupPending) {
        // 上次退出/过期清理未全部成功：先清掉本机会话记录，阻止旧会话复活，等待用户继续清理。
        await this.clearSession();
      } else if (signedIn && (!realSession || identity.phase === 'missing')) {
        await this.clearSession();
      }
      const hasSession = hasIdentity && signedIn && realSession && loginName.length > 0 && !cleanupPending;
      this.lastAuthoritativeSyncAt = 0;
      this.accountVerified = false;
      this.verifiedAccountKey = '';
      this.lastAppliedUpdatedAt = 0;
      this.mutate((draft: MeshSnapshot): void => {
        draft.autoReconnect = autoReconnect;
        draft.backgroundKeepAlive = keepAlive;
        draft.appearance = appearance;
        draft.language = language;
        draft.initialized = true;
        draft.connection = ConnectionState.Disconnected;
        draft.connectionCached = false;
        draft.connectionStale = false;
        draft.connectionError = '';
        draft.cleanupPending = cleanupPending;
        draft.apiConfigured = credentialDecision.configured;
        draft.apiIssue = credentialDecision.issue;
        draft.apiStored = credentialDecision.stored;
        if (cleanupPending) {
          draft.loginStage = LoginStage.SignedOut;
          draft.account = null;
          draft.devices = [];
          draft.loginError = 'cleanup_pending';
        } else if (hasSession) {
          draft.loginStage = LoginStage.SignedIn;
          draft.account = {
            loginName: loginName,
            displayName: displayName,
            avatarUrl: avatarUrl,
            tailnet: tailnet,
            loginMethod: method
          };
          draft.devices = cachedDevices;
          if (cachedDevices.length > 0) {
            this.markSelfOfflineIn(draft);
          }
        } else {
          draft.loginStage = LoginStage.SignedOut;
          draft.account = null;
          draft.devices = [];
        }
      });
      if (hasSession) {
        if (this.tunHostname.length === 0) {
          this.tunHostname = this.resolveHostname();
          void this.saveString(KEY_TUN_HOSTNAME, this.tunHostname);
        }
        const loaded = Date.now();
        const adopted = await this.tryAdoptExistingSession();
        console.info('[YMesh] startup loadMs=' + (loaded - started) + ' inspectMs=' + (Date.now() - loaded) +
          ' hasActiveOrPending=' + (adopted ? '1' : '0'));
        if (!adopted) {
          if (autoReconnect) {
            this.desiredConnected = true;
            this.startConnection(false);
          } else if (!this.appInBackground) {
            this.warmUpCore();
          }
        }
      }
    } catch (error) {
      console.warn('[YMesh] load preferences failed');
      this.mutate((draft: MeshSnapshot): void => {
        draft.initialized = true;
      });
    }
  }

  private addressOwnershipValid(): boolean {
    const key = this.currentAccountKey();
    return isValidTunAddress(this.tunAddress) && key.length > 0 && this.tunAddressOwner === key &&
      this.tunAddressNode.length > 0 && isSafeIdText(this.tunAddressNode, 128);
  }

  private async saveAddressOwnership(address: string, loginName: string, tailnet: string, nodeId: string): Promise<void> {
    const ownershipKey = loginName.length > 0 && tailnet.length > 0 ? loginName + '|' + tailnet : '';
    const safeNode = isSafeIdText(nodeId, 128) ? nodeId : '';
    const valid = isValidTunAddress(address) && ownershipKey.length > 0 && safeNode.length > 0;
    this.tunAddressOwner = valid ? ownershipKey : '';
    this.tunAddressNode = valid ? safeNode : '';
    const epoch = this.sessionEpoch;
    this.addressQueue = this.addressQueue.then(async (): Promise<void> => {
      // owner 是提交标记。先使旧记录失效，新地址和节点都落盘后才提交。
      if (epoch !== this.sessionEpoch || !await this.writeStringChecked(KEY_TUN_ADDRESS_OWNER, '')) {
        return;
      }
      if (await this.writeStringChecked(KEY_TUN_ADDRESS, valid ? address : '') &&
        await this.writeStringChecked(KEY_TUN_ADDRESS_NODE, valid ? safeNode : '') &&
        valid && epoch === this.sessionEpoch) {
        await this.writeStringChecked(KEY_TUN_ADDRESS_OWNER, ownershipKey);
      }
    });
    await this.addressQueue;
  }

  private async inspectExtensionSession(): Promise<ActiveExtensionSession | null> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return null;
    }
    const rpc = CoreRpc.getInstance();
    const opened = !rpc.isConnected();
    try {
      if (opened) {
        await rpc.connect(ctx.filesDir);
      }
      const reply = await rpc.request('inspect', 800, {
        opId: systemOperationId(),
        isCurrent: () => this.state.loginStage === LoginStage.SignedIn && !this.cleanupPending
      });
      if (!reply.startsWith('OK ')) {
        return null;
      }
      const parts = reply.split(' ');
      if (parts.length !== 4 || !isSafeIdText(parts[1], 64) || !isValidTunAddress(parts[2]) ||
        !isValidHostname(parts[3])) {
        return null;
      }
      return { opId: parts[1], address: parts[2], hostname: parts[3] };
    } catch (error) {
      return null;
    } finally {
      if (opened) {
        await rpc.close();
      }
    }
  }

  /** UI 进程重启：先向仍存活的扩展核实挂载会话、地址与身份，核实通过直接接管，不发送 connect/disconnect。 */
  private async tryAdoptExistingSession(attempt: number = 0): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return false;
    }
    const intent = this.intentSeq;
    const epoch = this.sessionEpoch;
    const op = this.activeOpId;
    const key = this.currentAccountKey();
    const current = (): boolean => intent === this.intentSeq && epoch === this.sessionEpoch &&
      key === this.currentAccountKey() && !this.cleanupPending && !this.identityUnavailable();
    const active = await this.inspectExtensionSession();
    if (!current() || op !== this.activeOpId) {
      return true;
    }
    if (active === null) {
      if (attempt > 0) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnecting;
          draft.connectionError = 'core_lost';
        });
      }
      return false;
    }
    const status = NativeCore.readStatusFile(ctx.filesDir);
    const now = Date.now();
    const identity = NativeCore.identityStatus(ctx.filesDir);
    const owned = status.profileVerified && key.length > 0 &&
      key === this.credentialKeyFor(status.loginName, status.tailnet) &&
      identity.phase === 'valid' && identity.profileVerified && identity.loginName === status.loginName &&
      identity.tailnet === status.tailnet && identity.selfNode !== null && status.selfNode !== null &&
      status.selfNode.id === identity.selfNode.id && isSafeIdText(status.selfNode.id, 128) &&
      status.selfNode.ipv4 === status.ipv4 && identity.ipv4 === status.ipv4 &&
      (this.tunAddressNode.length === 0 || this.tunAddressNode === status.selfNode.id);
    const fresh = owned && !status.stale && now >= status.updatedAtMs && now >= status.heartbeatMs &&
      status.updatedAtMs > 0 && now - status.updatedAtMs <= STATUS_FRESH_MS &&
      status.heartbeatMs > 0 && now - status.heartbeatMs <= HEARTBEAT_MAX_AGE_MS;
    if (status.phase === 'authorized' && !status.cached && status.session === active.opId && status.attached &&
      isValidTunAddress(status.ipv4) && status.ipv4 === active.address && fresh) {
      const account = this.buildAccountFromStatus(status);
      const devices = this.mapCoreDevices(status, active.opId);
      const verifiedKey = status.profileVerified && status.loginName.length > 0 && status.tailnet.length > 0
        ? this.credentialKeyFor(status.loginName, status.tailnet) : '';
      this.verifiedAccountKey = verifiedKey;
      this.accountVerified = verifiedKey.length > 0;
      this.tunAddress = status.ipv4;
      this.tunHostname = active.hostname;
      this.activeOpId = active.opId;
      this.connectAckOpId = active.opId;
      this.confirmDeadline = 0;
      this.authorizingSince = 0;
      this.verifying = false;
      this.desiredConnected = true;
      this.warmStarted = true;
      this.connectionMayExist = true;
      this.lastAppliedUpdatedAt = status.updatedAtMs;
      this.lastAuthoritativeSyncAt = this.statusSyncStamp(status);
      this.mutate((draft: MeshSnapshot): void => {
        draft.connection = ConnectionState.Connected;
        draft.connectionCached = false;
        draft.connectionStale = status.stale;
        draft.connectionError = '';
        draft.account = account;
        draft.devices = devices;
      });
      await this.saveAddressOwnership(status.ipv4, account.loginName, account.tailnet,
        status.selfNode !== null ? status.selfNode.id : '');
      if (!current() || this.activeOpId !== active.opId) {
        return true;
      }
      if (devices.length > 0) {
        void this.saveDeviceCache(account.loginName, account.tailnet, devices);
      }
      void this.refreshCredentialsForAccount(status.loginName, status.tailnet, verifiedKey);
      const runId = ++this.coreGeneration;
      this.startPolling(runId, 'vpn', active.opId);
      return true;
    }
    // 扩展报告有活跃会话但本机状态不足以核实：绝不发送 connect/disconnect 去拆掉幸存会话。
    this.warmStarted = true;
    this.connectionMayExist = true;
    this.desiredConnected = false;
    const retry = attempt < 5;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = retry ? ConnectionState.Connecting : ConnectionState.Disconnecting;
      draft.connectionError = retry ? '' : 'core_lost';
    });
    if (retry) {
      setTimeout(() => {
        if (current() && this.activeOpId === op) {
          void this.tryAdoptExistingSession(attempt + 1);
        }
      }, 1000);
    }
    return true;
  }

  private resourceLabel(res: Resource): string {
    if (this.abilityContext === undefined) {
      return '';
    }
    try {
      return this.abilityContext.resourceManager.getStringSync(res.id);
    } catch (error) {
      return '';
    }
  }

  private resolveHostname(): string {
    if (this.cachedHostname.length > 0) {
      return this.cachedHostname;
    }
    let raw = '';
    try {
      raw = deviceInfo.marketName;
      if (raw === undefined || raw.length === 0) {
        raw = deviceInfo.productModel;
      }
      raw = raw.trim();
      const brand = deviceInfo.brand !== undefined ? deviceInfo.brand.trim() : '';
      if (brand.length > 0 && raw.toLowerCase().startsWith(brand.toLowerCase() + ' ')) {
        raw = raw.substring(brand.length + 1).trim();
      }
    } catch (error) {
      raw = '';
    }
    let out = '';
    let lastDash = false;
    for (let i = 0; i < raw.length; i++) {
      const code = raw.charCodeAt(i);
      const isLower = code >= 97 && code <= 122;
      const isUpper = code >= 65 && code <= 90;
      const isDigit = code >= 48 && code <= 57;
      if (isLower || isDigit) {
        out += raw.charAt(i);
        lastDash = false;
      } else if (isUpper) {
        out += String.fromCharCode(code + 32);
        lastDash = false;
      } else if (!lastDash && out.length > 0) {
        out += '-';
        lastDash = true;
      }
    }
    while (out.endsWith('-')) {
      out = out.substring(0, out.length - 1);
    }
    if (out.length > 63) {
      out = out.substring(0, 63);
      while (out.endsWith('-')) {
        out = out.substring(0, out.length - 1);
      }
    }
    this.cachedHostname = out.length > 0 && isValidHostname(out) ? out : DEFAULT_HOSTNAME;
    return this.cachedHostname;
  }

  private validHostname(): string {
    const resolved = this.tunHostname.length > 0 ? this.tunHostname : this.resolveHostname();
    if (isValidHostname(resolved)) {
      return resolved;
    }
    return DEFAULT_HOSTNAME;
  }

  private wait(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  private errorCodeOf(error: string): string {
    const index = error.indexOf('|');
    return index >= 0 ? error.substring(0, index) : error;
  }

  private sanitizePhase(phase: string): string {
    if (phase === 'idle' || phase === 'warm' || phase === 'connecting' || phase === 'authorizing' ||
      phase === 'authorized' || phase === 'error') {
      return phase;
    }
    return 'unknown';
  }

  private mapRawCoreError(code: string): string {
    if (code === 'authkey_rejected') {
      return 'rejected';
    }
    if (code === 'network' || code === 'timeout' || code === 'connection_reset') {
      return code === 'timeout' ? 'timeout' : 'network';
    }
    return 'failed';
  }

  private connectErrorCode(raw: string): string {
    if (raw === 'denied') {
      return 'vpn_denied';
    }
    if (raw === 'occupied') {
      return 'vpn_occupied';
    }
    if (raw === 'network' || raw === 'timeout' || raw === 'connection_reset') {
      return 'network';
    }
    if (raw === 'address') {
      return 'address';
    }
    if (raw === 'core_lost' || raw === 'extension_lost' || raw === 'session_lost') {
      return 'core_lost';
    }
    return 'vpn_failed';
  }

  private connectErrorResource(raw: string): Resource {
    if (raw === 'denied') {
      return $r('app.string.toast_vpn_denied');
    }
    if (raw === 'occupied') {
      return $r('app.string.toast_vpn_occupied');
    }
    if (raw === 'network' || raw === 'timeout' || raw === 'connection_reset') {
      return $r('app.string.login_err_network');
    }
    if (raw === 'address') {
      return $r('app.string.toast_tun_address_invalid');
    }
    if (raw === 'core_stop') {
      return $r('app.string.toast_vpn_start_failed');
    }
    return $r('app.string.toast_vpn_start_failed');
  }

  private showStoreToast(code: string, message: Resource): void {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    try {
      window.getLastWindow(ctx).then((win) => {
        try {
          showAppToast(win.getUIContext(), message);
        } catch (error) {
          // 窗口不可用时保留快照中的连接错误文案。
        }
      }).catch(() => {
        // 无窗口时由界面展示 connectionError。
      });
    } catch (error) {
      // 无窗口时由界面展示 connectionError。
    }
  }

  // ---------- 操作标识与身份互斥 ----------

  private isOpCurrent(opId: string): boolean {
    return opId.length > 0 && opId === this.activeOpId && !this.cleanupPending &&
      this.state.loginStage === LoginStage.SignedIn;
  }

  private acquireIdentityLock(): Promise<() => void> {
    return new Promise<() => void>((resolve: (release: () => void) => void) => {
      const grant = (): void => {
        this.identityBusy = true;
        let released = false;
        resolve(() => {
          if (released) {
            return;
          }
          released = true;
          this.identityBusy = false;
          const next = this.identityQueue.shift();
          if (next !== undefined) {
            next();
          }
        });
      };
      if (!this.identityBusy && this.identityQueue.length === 0) {
        grant();
      } else {
        this.identityQueue.push(grant);
      }
    });
  }

  private identityUnavailable(): boolean {
    return this.identityBusy || this.identityQueue.length > 0;
  }

  private enqueueCredential(task: () => Promise<string>): Promise<string> {
    const run: Promise<string> = this.credentialQueue.then((): Promise<string> => {
      return task();
    });
    this.credentialQueue = run.then((): void => {
    }, (): void => {
    });
    return run;
  }

  // ---------- 凭据 ----------

  private async readPrefString(key: string): Promise<string> {
    if (this.prefs === undefined) {
      return '';
    }
    try {
      return String(await this.prefs.get(key, ''));
    } catch (error) {
      return '';
    }
  }

  private async writeStringChecked(key: string, value: string): Promise<boolean> {
    if (this.prefs === undefined) {
      return false;
    }
    try {
      await this.prefs.put(key, value);
      await this.prefs.flush();
      return true;
    } catch (error) {
      console.warn('[YMesh] save preference failed');
      return false;
    }
  }

  private async writeBoolChecked(key: string, value: boolean): Promise<boolean> {
    if (this.prefs === undefined) {
      return false;
    }
    try {
      await this.prefs.put(key, value);
      await this.prefs.flush();
      return true;
    } catch (error) {
      console.warn('[YMesh] save preference failed');
      return false;
    }
  }

  private loadCredentialRecord(): Promise<CredentialRecord> {
    const epoch = this.sessionEpoch;
    const key = this.currentAccountKey();
    const task = this.credentialQueue.then((): Promise<CredentialRecord> =>
      this.readCredentialRecord(epoch, key));
    this.credentialQueue = task.then((): void => {}, (): void => {});
    return task;
  }

  private async readCredentialRecord(epoch: number, key: string): Promise<CredentialRecord> {
    const empty: CredentialRecord = {
      clientId: '', secret: '', binding: '', stored: false, issue: '', usable: false
    };
    if (this.prefs === undefined) {
      return empty;
    }
    let id = '';
    let binding = '';
    let legacy = '';
    try {
      if (prefBool(await this.prefs.get(KEY_API_PENDING, false) as boolean, true)) {
        return { clientId: '', secret: '', binding: '', stored: true, issue: 'binding_required', usable: false };
      }
      id = String(await this.prefs.get(KEY_API_CLIENT_ID, ''));
      binding = String(await this.prefs.get(KEY_API_BINDING, ''));
      legacy = String(await this.prefs.get(KEY_API_CLIENT_SECRET, ''));
    } catch (error) {
      return { clientId: '', secret: '', binding: '', stored: false, issue: 'secure_unavailable', usable: false };
    }
    const current = (): boolean => epoch === this.sessionEpoch && key === this.currentAccountKey();
    const secure = await loadApiSecret();
    if (!current()) {
      return empty;
    }
    let secret = '';
    let issue = '';
    let stored = false;
    if (legacy.length > 0) {
      stored = true;
      if (secure.status === 'ok') {
        if (secure.secret === legacy) {
          const cleared = await this.writeStringChecked(KEY_API_CLIENT_SECRET, '');
          const remain = cleared ? await this.readPrefString(KEY_API_CLIENT_SECRET) : legacy;
          if (remain.length === 0) {
            secret = secure.secret;
          } else {
            issue = 'migration_failed';
          }
        } else {
          issue = 'migration_conflict';
        }
      } else if (secure.status === 'not_found') {
        const saved = await saveApiSecret(legacy);
        if (saved) {
          const verified = await loadApiSecret();
          if (current() && verified.status === 'ok' && verified.secret === legacy) {
            const cleared = await this.writeStringChecked(KEY_API_CLIENT_SECRET, '');
            const remain = cleared ? await this.readPrefString(KEY_API_CLIENT_SECRET) : legacy;
            if (remain.length === 0) {
              secret = legacy;
            } else {
              issue = 'migration_failed';
            }
          } else {
            issue = 'migration_failed';
          }
        } else {
          issue = 'migration_failed';
        }
      } else {
        issue = 'secure_unavailable';
      }
    } else if (secure.status === 'ok') {
      secret = secure.secret;
      stored = true;
    } else if (secure.status === 'error') {
      stored = id.length > 0 || binding.length > 0;
      issue = 'secure_unavailable';
    }
    let usable = false;
    if (issue.length === 0) {
      if (secret.length > 0 && id.length > 0) {
        usable = true;
        if (binding.length === 0) {
          issue = 'binding_required';
          usable = false;
        }
      } else if (secret.length > 0 || id.length > 0) {
        issue = 'binding_required';
      }
    }
    if (issue.length > 0) {
      usable = false;
    }
    return { clientId: id, secret: secret, binding: binding, stored: stored, issue: issue, usable: usable };
  }

  private credentialKeyFor(loginName: string, tailnet: string): string {
    if (loginName.length === 0 || tailnet.length === 0) {
      return '';
    }
    return loginName + '|' + tailnet;
  }

  private computeCredentialDecision(rec: CredentialRecord, verifiedKey: string): CredentialDecision {
    let configured = false;
    let issue = rec.issue;
    if (issue.length === 0) {
      if (rec.usable) {
        if (rec.binding.length === 0) {
          issue = 'binding_required';
        } else if (verifiedKey.length > 0) {
          if (rec.binding === verifiedKey) {
            configured = true;
          } else {
            issue = 'binding_required';
          }
        }
      } else if (rec.stored) {
        issue = 'binding_required';
      }
    }
    return {
      configured: configured,
      issue: issue,
      stored: rec.stored,
      clientId: rec.usable ? rec.clientId : '',
      secret: rec.usable ? rec.secret : '',
      binding: rec.binding
    };
  }

  private storeCredentialMemory(decision: CredentialDecision): void {
    this.apiClientId = decision.clientId;
    this.apiClientSecret = decision.secret;
    this.apiBindingKey = decision.binding;
    this.apiStored = decision.stored;
    this.credentialRevision++;
  }

  private clearCredentialUsage(): void {
    this.apiClientId = '';
    this.apiClientSecret = '';
    this.apiBindingKey = '';
    this.credentialRevision++;
  }

  private async refreshCredentialsForAccount(loginName: string, tailnet: string, verifiedKey: string): Promise<void> {
    const seq = ++this.accountConfirmSeq;
    const rec = await this.loadCredentialRecord();
    if (seq !== this.accountConfirmSeq || this.verifiedAccountKey !== verifiedKey) {
      return;
    }
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending) {
      return;
    }
    const account = this.state.account;
    if (verifiedKey.length > 0 && (account === null || account.loginName !== loginName || account.tailnet !== tailnet)) {
      return;
    }
    const decision = this.computeCredentialDecision(rec, verifiedKey);
    this.storeCredentialMemory(decision);
    this.mutate((draft: MeshSnapshot): void => {
      draft.apiConfigured = decision.configured;
      draft.apiIssue = decision.issue;
      draft.apiStored = decision.stored;
    });
  }

  private currentAccountKey(): string {
    const account = this.state.account;
    if (account === null) {
      return '';
    }
    return this.credentialKeyFor(account.loginName, account.tailnet);
  }

  private credentialContextValid(epoch: number, key: string): boolean {
    return this.state.loginStage === LoginStage.SignedIn && !this.cleanupPending &&
      this.sessionEpoch === epoch && this.accountVerified && this.verifiedAccountKey === key &&
      this.currentAccountKey() === key;
  }

  // 只有已读回的完整旧记录才可以解除事务标记。回滚失败保留标记，重启也要求重绑。
  private async restoreCredentialStorage(oldStatus: string, oldSecret: string, oldId: string,
    oldBinding: string, wasPending: boolean): Promise<void> {
    const actual = await loadApiSecret();
    if (oldStatus !== actual.status || actual.secret !== oldSecret) {
      if (oldStatus === 'ok') {
        await saveApiSecret(oldSecret);
      } else if (oldStatus === 'not_found') {
        await removeApiSecret();
      }
    }
    await this.writeStringChecked(KEY_API_CLIENT_ID, oldId);
    await this.writeStringChecked(KEY_API_BINDING, oldBinding);
    const check = await loadApiSecret();
    try {
      if (!wasPending && this.prefs !== undefined && check.status === oldStatus && check.secret === oldSecret &&
        await this.prefs.get(KEY_API_CLIENT_ID, '') === oldId &&
        await this.prefs.get(KEY_API_BINDING, '') === oldBinding &&
        await this.writeBoolChecked(KEY_API_PENDING, false)) {
        return;
      }
    } catch (error) {
      // 下面统一撤销使用权。
    }
    await this.writeBoolChecked(KEY_API_PENDING, true);
    this.clearCredentialUsage();
    this.apiStored = true;
    this.mutate((draft: MeshSnapshot): void => {
      draft.apiStored = true;
      draft.apiConfigured = false;
      draft.apiIssue = 'binding_required';
    });
  }

  async setApiCredentials(clientId: string, clientSecret: string): Promise<string> {
    const id = clientId.trim();
    const secret = clientSecret.trim();
    const epoch = this.sessionEpoch;
    const key = this.currentAccountKey();
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending || this.identityUnavailable()) {
      return 'not_signed_in';
    }
    if (id.length === 0 || secret.length === 0) {
      return 'incomplete';
    }
    if (!this.credentialContextValid(epoch, key) || key.length === 0) {
      return 'not_verified';
    }
    return await this.enqueueCredential(async (): Promise<string> => {
      const current = (): boolean => this.credentialContextValid(epoch, key);
      if (!current() || this.prefs === undefined) {
        return 'not_signed_in';
      }
      const oldSecure = await loadApiSecret();
      if (oldSecure.status === 'error') {
        return 'failed';
      }
      let oldId = '';
      let oldBinding = '';
      let legacy = '';
      let wasPending = false;
      try {
        oldId = String(await this.prefs.get(KEY_API_CLIENT_ID, ''));
        oldBinding = String(await this.prefs.get(KEY_API_BINDING, ''));
        legacy = String(await this.prefs.get(KEY_API_CLIENT_SECRET, ''));
        wasPending = prefBool(await this.prefs.get(KEY_API_PENDING, false) as boolean, true);
      } catch (error) {
        return 'failed';
      }
      if (!current() || !await this.writeBoolChecked(KEY_API_PENDING, true)) {
        return current() ? 'failed' : 'not_signed_in';
      }
      const staged = current() && await saveApiSecret(secret) &&
        current() && await this.writeStringChecked(KEY_API_CLIENT_ID, id) &&
        current() && await this.writeStringChecked(KEY_API_BINDING, key) &&
        current() && (legacy.length === 0 || await this.writeStringChecked(KEY_API_CLIENT_SECRET, ''));
      const ready = staged && current();
      const committed = ready && await this.writeBoolChecked(KEY_API_PENDING, false);
      if (!committed || !current()) {
        // 清标记时 flush 失败也可能已经修改偏好内存。先重建标记，才能安全开始跨存储回滚。
        if (!ready || await this.writeBoolChecked(KEY_API_PENDING, true)) {
          await this.restoreCredentialStorage(oldSecure.status, oldSecure.secret, oldId, oldBinding, wasPending);
        }
        return current() ? 'failed' : 'not_signed_in';
      }
      this.apiClientId = id;
      this.apiClientSecret = secret;
      this.apiBindingKey = key;
      this.apiStored = true;
      this.credentialRevision++;
      this.mutate((draft: MeshSnapshot): void => {
        draft.apiConfigured = true;
        draft.apiIssue = '';
        draft.apiStored = true;
      });
      return 'ok';
    });
  }

  async clearApiCredentials(): Promise<boolean> {
    const epoch = this.sessionEpoch;
    const key = this.currentAccountKey();
    const current = (): boolean => epoch === this.sessionEpoch && key === this.currentAccountKey() &&
      !this.cleanupPending && !this.identityUnavailable();
    const result = await this.enqueueCredential(async (): Promise<string> => {
      if (!current()) {
        return 'failed';
      }
      const removed = await removeApiSecret();
      if (!removed) {
        return 'failed';
      }
      const idOk = await this.writeStringChecked(KEY_API_CLIENT_ID, '');
      const bindOk = await this.writeStringChecked(KEY_API_BINDING, '');
      const legacyOk = await this.writeStringChecked(KEY_API_CLIENT_SECRET, '');
      const legacyGone = legacyOk && (await this.readPrefString(KEY_API_CLIENT_SECRET)).length === 0;
      const allOk = idOk && bindOk && legacyGone && await this.writeBoolChecked(KEY_API_PENDING, false);
      if (!current()) {
        return 'failed';
      }
      this.clearCredentialUsage();
      this.apiBindingKey = '';
      this.apiStored = !allOk ? (await this.readPrefString(KEY_API_CLIENT_ID)).length > 0 : false;
      if (allOk) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.apiConfigured = false;
          draft.apiIssue = '';
          draft.apiStored = false;
        });
        return 'ok';
      }
      const storedNow = (await this.readPrefString(KEY_API_CLIENT_ID)).length > 0 ||
        (await this.readPrefString(KEY_API_CLIENT_SECRET)).length > 0;
      this.apiStored = storedNow;
      this.mutate((draft: MeshSnapshot): void => {
        draft.apiConfigured = false;
        draft.apiIssue = 'clear_failed';
        draft.apiStored = storedNow;
      });
      return 'failed';
    });
    return result === 'ok';
  }

  // ---------- 网络监听与前后台 ----------

  private registerNetworkListener(): void {
    if (this.netConn !== undefined) {
      return;
    }
    try {
      const conn = connection.createNetConnection();
      conn.register((err) => {
        if (err) {
          console.warn('[YMesh] net connection register failed');
        }
      });
      conn.on('netAvailable', () => {
        this.onNetworkChanged();
      });
      conn.on('netCapabilitiesChange', () => {
        this.onNetworkChanged();
      });
      conn.on('netLost', () => {
        this.onNetworkChanged();
      });
      this.netConn = conn;
    } catch (error) {
      console.warn('[YMesh] network listener unavailable');
    }
  }

  private onNetworkChanged(): void {
    if (this.networkTimer >= 0) {
      clearTimeout(this.networkTimer);
    }
    this.networkTimer = setTimeout(() => {
      this.networkTimer = -1;
      if (this.state.connection === ConnectionState.Connected) {
        void this.refreshOnForeground();
        return;
      }
      if (this.state.connection === ConnectionState.Disconnected) {
        this.tryReconnectIfNeeded();
      }
    }, NETWORK_DEBOUNCE_MS);
  }

  private shouldKeepBackgroundTask(): boolean {
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending || !this.state.backgroundKeepAlive) {
      return false;
    }
    if (this.state.connection === ConnectionState.Connected) {
      return true;
    }
    return this.state.connection === ConnectionState.Connecting && this.appInBackground;
  }

  private scheduleBackgroundRetry(): void {
    if (this.backgroundRetryTimer >= 0) {
      return;
    }
    this.backgroundRetryTimer = setTimeout(() => {
      this.backgroundRetryTimer = -1;
      this.syncBackgroundTask();
    }, BACKGROUND_RETRY_MS);
  }

  private syncBackgroundTask(): void {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    const shouldRun = this.shouldKeepBackgroundTask();
    if (!shouldRun) {
      this.backgroundTaskSuppressed = false;
    }
    if (shouldRun) {
      if (this.backgroundTaskSuppressed) {
        return;
      }
      if (backgroundKeeper.isActive()) {
        return;
      }
      if (backgroundKeeper.isStarting()) {
        return;
      }
      void backgroundKeeper.start(ctx).then((ok: boolean) => {
        if (!ok && this.shouldKeepBackgroundTask()) {
          this.scheduleBackgroundRetry();
        }
      }).catch(() => {
        if (this.shouldKeepBackgroundTask()) {
          this.scheduleBackgroundRetry();
        }
      });
      return;
    }
    if (backgroundKeeper.isActive() || backgroundKeeper.isStarting() || backgroundKeeper.needsStop()) {
      void backgroundKeeper.stop(ctx).then((ok: boolean) => {
        if (!ok && backgroundKeeper.needsStop()) {
          this.scheduleBackgroundRetry();
        }
      }).catch(() => {
        if (backgroundKeeper.needsStop()) {
          this.scheduleBackgroundRetry();
        }
      });
    }
  }

  private async stopBackgroundConfirmed(): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return true;
    }
    try {
      return await backgroundKeeper.stop(ctx);
    } catch (error) {
      return false;
    }
  }

  onAppBackground(): void {
    this.appInBackground = true;
    this.syncBackgroundTask();
    if (this.state.loginStage === LoginStage.SignedIn && this.state.connection === ConnectionState.Disconnected &&
      this.warmStarted && !this.cleanupPending) {
      this.releaseWarmForBackground();
    }
  }

  onAppForeground(): void {
    this.appInBackground = false;
    this.backgroundTaskSuppressed = false;
    if (this.warmReleaseTimer >= 0) {
      clearTimeout(this.warmReleaseTimer);
      this.warmReleaseTimer = -1;
    }
    this.warmReleasePending = false;
    this.syncBackgroundTask();
    // 浏览器授权由 Tailscale 内核轮询确认；回前台后立即消费结果。
    if (this.state.loginStage === LoginStage.AwaitingBrowser && this.pollMode === 'browser') {
      this.pollTick();
      return;
    }
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending) {
      return;
    }
    if (this.pendingLoginConnect && this.state.connection === ConnectionState.Disconnected) {
      this.pendingLoginConnect = false;
      if (this.desiredConnected) {
        this.startConnection(true);
        return;
      }
    }
    if (this.state.connection === ConnectionState.Connected) {
      void this.refreshOnForeground();
      return;
    }
    if (this.state.connection === ConnectionState.Connecting) {
      if (this.pollTimer < 0 && this.pollMode.length > 0) {
        // 重新进入前台时继续观察当前连接操作的状态；不新建连接意图。
        this.pollTimer = setInterval(() => {
          this.pollTick();
        }, POLL_INTERVAL_MS);
      }
      const active = this.activeOpId;
      if (active.length > 0 && this.pollMode === 'vpn') {
        this.pollTick();
      }
      return;
    }
    if (this.state.connection === ConnectionState.Disconnected) {
      if (this.desiredConnected && this.state.autoReconnect && !this.tryReconnectIfNeeded()) {
        void this.ensureWarmAlive();
      } else if (!this.desiredConnected) {
        void this.ensureWarmAlive();
      }
    }
  }

  private async refreshOnForeground(): Promise<void> {
    const ctx = this.abilityContext;
    const op = this.activeOpId;
    if (ctx === undefined || op.length === 0 || !this.isOpCurrent(op)) {
      return;
    }
    if (this.pollTimer < 0) {
      this.restartVpnPoll();
    }
    const rpc = CoreRpc.getInstance();
    let requested = false;
    try {
      if (!rpc.isConnected()) {
        await rpc.connect(ctx.filesDir);
      }
      const reply = await rpc.request('refresh', 3000, {
        opId: systemOperationId(),
        isCurrent: () => this.isOpCurrent(op)
      });
      requested = reply === 'OK';
    } catch (error) {
      requested = false;
    }
    if (!this.isOpCurrent(op)) {
      return;
    }
    if (!requested) {
      this.startVerify(op);
    }
  }

  private restartVpnPoll(): void {
    const runId = ++this.coreGeneration;
    this.startPolling(runId, 'vpn', this.activeOpId);
  }

  private async ensureWarmAlive(): Promise<void> {
    if (this.state.loginStage !== LoginStage.SignedIn || this.state.connection !== ConnectionState.Disconnected ||
      this.appInBackground || this.cleanupPending || this.identityUnavailable() || this.abilityContext === undefined) {
      return;
    }
    if (this.warmReleasePromise !== null) {
      await this.warmReleasePromise;
      if (this.state.connection !== ConnectionState.Disconnected || this.appInBackground) {
        return;
      }
    }
    if (!this.warmStarted) {
      this.warmUpCore();
      return;
    }
    const rpc = CoreRpc.getInstance();
    try {
      if (!rpc.isConnected()) {
        await rpc.connect(this.abilityContext.filesDir);
      }
      const reply = await rpc.request('ping', 1500);
      if (reply !== 'OK') {
        throw new Error('bad ping');
      }
    } catch (error) {
      await rpc.close();
      this.warmStarted = false;
      if (!this.appInBackground && this.state.connection === ConnectionState.Disconnected && !this.cleanupPending) {
        this.warmUpCore();
      }
    }
  }

  private warmUpCore(): void {
    if (!this.addressOwnershipValid() || this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending || this.identityUnavailable() ||
      this.abilityContext === undefined || this.warmStarted || this.appInBackground) {
      return;
    }
    this.warmStarted = true;
    const ctx = this.abilityContext;
    const hostname = this.validHostname();
    if (this.warmReleasePromise !== null) {
      const pending = this.warmReleasePromise;
      void pending.then(() => {
        if (!this.warmStarted || this.cleanupPending || this.state.connection !== ConnectionState.Disconnected) {
          return;
        }
        void this.startWarmAbility(ctx, hostname, false);
      });
      return;
    }
    void this.startWarmAbility(ctx, hostname, false);
  }

  private async startWarmAbility(ctx: common.UIAbilityContext, hostname: string, reportError: boolean): Promise<boolean> {
    const result: VpnStartResult = await VpnController.start(ctx, hostname);
    if (!result.ok) {
      this.warmStarted = false;
      if (reportError) {
        this.showStoreToast('vpn_failed', $r('app.string.toast_vpn_start_failed'));
      }
      return false;
    }
    this.warmStarted = true;
    return true;
  }

  private releaseWarmForBackground(): void {
    if (this.warmReleaseTimer >= 0) {
      clearTimeout(this.warmReleaseTimer);
      this.warmReleaseTimer = -1;
    }
    void this.releaseWarmCore().then((ok: boolean) => {
      this.warmReleasePending = !ok;
      if (!ok && this.appInBackground && this.state.loginStage === LoginStage.SignedIn) {
        this.scheduleWarmReleaseRetry();
      }
    });
  }

  private scheduleWarmReleaseRetry(): void {
    if (this.warmReleaseTimer >= 0) {
      return;
    }
    this.warmReleaseTimer = setTimeout(() => {
      this.warmReleaseTimer = -1;
      if (this.appInBackground && this.warmReleasePending && this.state.loginStage === LoginStage.SignedIn &&
        this.state.connection === ConnectionState.Disconnected && !this.cleanupPending) {
        this.releaseWarmForBackground();
      }
    }, WARM_RELEASE_RETRY_MS);
  }

  /**
   * 释放扩展与内核：确认 release（卸载 TUN + destroy + 内核停稳）并由系统受理停止扩展能力；
   * 任一步未确认都返回 false，不伪造成功，供恢复/退出/后台释放重试。
   */
  private releaseWarmCore(): Promise<boolean> {
    if (this.warmReleasePromise !== null) {
      return this.warmReleasePromise;
    }
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      this.warmStarted = false;
      this.connectionMayExist = false;
      return Promise.resolve(true);
    }
    const run = this.doReleaseWarm(ctx);
    this.warmReleasePromise = run;
    return run.then((ok: boolean) => {
      if (this.warmReleasePromise === run) {
        this.warmReleasePromise = null;
      }
      return ok;
    }, (error: Error) => {
      if (this.warmReleasePromise === run) {
        this.warmReleasePromise = null;
      }
      return false;
    });
  }

  private async doReleaseWarm(ctx: common.UIAbilityContext): Promise<boolean> {
    const opId = newOperationId('release');
    this.activeOpId = opId;
    const rpc = CoreRpc.getInstance();
    let released = false;
    let unreachable = false;
    if (!rpc.isConnected()) {
      try {
        await rpc.connect(ctx.filesDir);
      } catch (error) {
        unreachable = true;
      }
    }
    if (!unreachable) {
      try {
        if (this.cleanupPending) {
          // 清理待办的冷启动不会走接管逻辑，先向幸存扩展声明新的控制进程。
          await rpc.request('inspect', 1000, {
            opId: systemOperationId(), isCurrent: () => this.activeOpId === opId
          });
        }
        const reply = await rpc.request('release', RELEASE_RPC_TIMEOUT_MS, {
          opId: opId,
          isCurrent: () => this.activeOpId === opId
        });
        released = reply === 'OK';
      } catch (error) {
        const msg = (error as Error).message;
        if (msg === 'not connected' || msg === 'socket closed') {
          unreachable = true;
        } else {
          released = false;
        }
      }
    }
    if (unreachable) {
      // 系统仅受理停止请求时不允许恢复身份。待清理重试还会在原生层验证目录独占权。
      const result = await VpnController.requestStop(ctx);
      released = result === 'absent' || (this.cleanupPending && result === 'accepted');
    } else if (released) {
      released = await VpnController.stop(ctx);
    }
    if (released) {
      await rpc.close();
      this.warmStarted = false;
      this.connectionMayExist = false;
      return true;
    }
    return false;
  }

  // ---------- 连接意图与生命周期 ----------

  private startConnection(manual: boolean): void {
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending || this.identityUnavailable()) {
      return;
    }
    if (this.state.connection !== ConnectionState.Disconnected) {
      return;
    }
    if (this.abilityContext === undefined) {
      return;
    }
    if (manual) {
      this.retryAttempt = 0;
      this.desiredConnected = true;
    } else if (!this.desiredConnected) {
      return;
    }
    this.pendingLoginConnect = false;
    this.clearRetryTimer();
    const intent = ++this.intentSeq;
    this.connectStartedAt = Date.now();
    this.connectAckAt = 0;
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.authorizingSince = 0;
    this.lastAppliedUpdatedAt = 0;
    this.verifying = false;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Connecting;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = '';
      draft.loginError = '';
    });
    void this.runConnectIntent(intent);
  }

  private async runConnectIntent(intent: number): Promise<void> {
    if (this.warmReleasePromise !== null) {
      try {
        await this.warmReleasePromise;
      } catch (error) {
        // 释放失败由后续流程报告。
      }
    }
    if (intent !== this.intentSeq || !this.desiredConnected || this.cleanupPending ||
      this.state.loginStage !== LoginStage.SignedIn || this.state.connection !== ConnectionState.Connecting) {
      return;
    }
    if (this.abilityContext === undefined) {
      return;
    }
    const opId = newOperationId('connect');
    this.activeOpId = opId;
    if (!this.addressOwnershipValid()) {
      console.info('[YMesh] connect requires address refresh');
      this.launchSessionRefresh(opId);
      return;
    }
    this.launchVpnConnect(opId);
  }

  private beginCoreRun(authKey: string): number {
    this.stopPolling();
    const runId = ++this.coreGeneration;
    if (this.abilityContext !== undefined) {
      try {
        console.info('[YMesh] launch core');
        NativeCore.loginStart(this.abilityContext.filesDir, authKey, this.validHostname());
      } catch (error) {
        console.warn('[YMesh] native loginStart failed');
      }
    }
    return runId;
  }

  private launchSessionRefresh(opId: string): void {
    if (this.abilityContext === undefined) {
      this.failConnect(opId, 'failed');
      return;
    }
    const runId = this.beginCoreRun('');
    this.confirmDeadline = Date.now() + CONNECT_TOTAL_TIMEOUT_MS;
    this.uiCoreOwned = true;
    this.startPolling(runId, 'session', opId);
  }

  private launchVpnConnect(opId: string): void {
    if (!this.isOpCurrent(opId)) {
      return;
    }
    this.stopPolling();
    const runId = ++this.coreGeneration;
    // 启动 Promise 未返回也要有上限；ACK 到达后再切换为状态确认期限。
    this.confirmDeadline = Date.now() + CONNECT_TOTAL_TIMEOUT_MS;
    this.startPolling(runId, 'vpn', opId);
    void this.performConnect(opId);
  }

  private async performConnect(opId: string): Promise<void> {
    const started = Date.now();
    console.info('[YMesh] connect prepareMs=' + (started - this.connectStartedAt));
    const result = await this.connectViaExtension(opId);
    if (result === 'adopted') {
      return;
    }
    if (result === 'ok') {
      if (!this.isOpCurrent(opId)) {
        return;
      }
      this.connectAckAt = Date.now();
      console.info('[YMesh] connect extensionMs=' + (this.connectAckAt - started));
      this.connectAckOpId = opId;
      this.confirmDeadline = this.connectAckAt + STATUS_CONFIRM_TIMEOUT_MS;
      this.pollTick();
      return;
    }
    if (result === 'superseded') {
      if (this.isOpCurrent(opId)) {
        this.failConnect(opId, 'failed');
      }
      return;
    }
    if (!this.isOpCurrent(opId)) {
      return;
    }
    this.failConnect(opId, result);
  }

  private async connectViaExtension(opId: string): Promise<string> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return 'failed';
    }
    const hostname = this.validHostname();
    const address = this.tunAddress;
    if (!isValidTunAddress(address) || !this.addressOwnershipValid()) {
      return 'address';
    }
    const deadline = Date.now() + CONNECT_TOTAL_TIMEOUT_MS;
    const rpc = CoreRpc.getInstance();
    let startAttempts = 0;
    // 系统已受理启动时，扩展的本地 socket 可能尚未监听。先探测就绪，避免重复拉起。
    let startupProbeUntil = 0;
    let authDenied = false;
    const unsubscribeAuth = VpnController.watchAuthorization((granted: boolean): void => {
      if (!granted) {
        authDenied = true;
        // 拒绝授权立即终止当前连接意图，不等在途 RPC/扩展启动返回后再纠正状态。
        if (this.isOpCurrent(opId)) {
          this.failConnect(opId, 'denied');
        }
      }
    });
    try {
    while (Date.now() < deadline) {
      if (authDenied) {
        return 'denied';
      }
      if (!this.isOpCurrent(opId)) {
        return 'superseded';
      }
      if (!rpc.isConnected()) {
        try {
          await rpc.connect(ctx.filesDir);
          if (authDenied) {
            return 'denied';
          }
        } catch (error) {
          if (!this.isOpCurrent(opId)) {
            return 'superseded';
          }
          if (startAttempts < 3 && Date.now() >= startupProbeUntil) {
            startAttempts++;
            const started = await VpnController.start(ctx, hostname);
            if (!this.isOpCurrent(opId)) {
              return 'superseded';
            }
            if (authDenied) {
              return 'denied';
            }
            if (!started.ok) {
              if (started.code === 'denied' || started.code === 'occupied') {
                return started.code;
              }
              if (startAttempts >= 3) {
                return started.code.length > 0 ? started.code : 'failed';
              }
            } else {
              this.warmStarted = true;
              startupProbeUntil = Date.now() + 500;
            }
          }
          await this.wait(Date.now() < startupProbeUntil ? 50 : 150);
          continue;
        }
      }
      if (!this.isOpCurrent(opId)) {
        return 'superseded';
      }
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        break;
      }
      const timeout = Math.min(CONNECT_RPC_TIMEOUT_MS, remaining);
      if (authDenied) {
        return 'denied';
      }
      this.connectionMayExist = true;
      try {
        const reply = await rpc.request('connect ' + address + ' ' + hostname, timeout, {
          opId: opId,
          isCurrent: () => this.isOpCurrent(opId)
        });
        if (authDenied) {
          return 'denied';
        }
        if (!this.isOpCurrent(opId)) {
          return 'superseded';
        }
        if (reply === 'OK') {
          this.warmStarted = true;
          return 'ok';
        }
        if (reply === 'ERR:superseded') {
          return 'superseded';
        }
        if (reply === 'ERR:active') {
          const adopted = await this.tryAdoptExistingSession();
          return adopted ? 'adopted' : 'failed';
        }
        if (reply.startsWith('ERR:')) {
          return reply.substring(4);
        }
        return 'failed';
      } catch (error) {
        if (authDenied) {
          return 'denied';
        }
        const msg = (error as Error).message;
        if (msg === 'superseded' || !this.isOpCurrent(opId)) {
          return 'superseded';
        }
        if (msg === 'timeout') {
          return authDenied ? 'denied' : 'timeout';
        }
        if (msg === 'not connected' || msg === 'socket closed') {
          await rpc.close();
          if (!this.isOpCurrent(opId)) {
            return 'superseded';
          }
          this.warmStarted = false;
          if (startAttempts < 3 && Date.now() >= startupProbeUntil) {
            startAttempts++;
            const started = await VpnController.start(ctx, hostname);
            if (!this.isOpCurrent(opId)) {
              return 'superseded';
            }
            if (!started.ok) {
              if (started.code === 'denied' || started.code === 'occupied') {
                return started.code;
              }
              if (startAttempts >= 3) {
                return started.code.length > 0 ? started.code : 'failed';
              }
            } else {
              this.warmStarted = true;
              startupProbeUntil = Date.now() + 500;
            }
          }
          await this.wait(Date.now() < startupProbeUntil ? 50 : 120);
          continue;
        }
        return 'failed';
      }
    }
    return authDenied ? 'denied' : 'timeout';
    } finally {
      unsubscribeAuth();
    }
  }

  private failConnect(opId: string, rawCode: string): void {
    if (!this.isOpCurrent(opId)) {
      return;
    }
    const terminal = rawCode === 'denied' || rawCode === 'occupied' || rawCode === 'start_timeout';
    const errorCode = this.connectErrorCode(rawCode);
    const messageRes = this.connectErrorResource(rawCode);
    if (terminal) {
      this.desiredConnected = false;
      this.retryAttempt = 0;
    }
    this.intentSeq++;
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.authorizingSince = 0;
    const discOp = newOperationId('disc');
    this.activeOpId = discOp;
    this.stopPolling();
    const had = this.connectionMayExist || this.uiCoreOwned;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Disconnecting;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = errorCode;
    });
    void (async (): Promise<void> => {
      const ok = had ? await this.runCleanup(discOp) : true;
      if (!this.isOpCurrent(discOp)) {
        return;
      }
      if (!ok) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnecting;
          draft.connectionError = 'disconnect_failed';
        });
        this.showStoreToast('disconnect_failed', $r('app.string.toast_disconnect_failed'));
        return;
      }
      this.markDisconnectedState(errorCode);
      this.showStoreToast(errorCode, messageRes);
      if (this.desiredConnected && this.state.autoReconnect && !terminal) {
        this.scheduleRetry();
      }
      if (this.appInBackground && this.warmStarted) {
        this.releaseWarmForBackground();
      }
    })();
  }

  private disconnectCore(): void {
    if (this.state.loginStage !== LoginStage.SignedIn) {
      return;
    }
    this.pendingLoginConnect = false;
    if (this.state.connection === ConnectionState.Disconnected) {
      this.desiredConnected = false;
      this.clearRetryTimer();
      this.retryAttempt = 0;
      if (this.appInBackground && this.warmStarted) {
        this.releaseWarmForBackground();
      }
      return;
    }
    if (this.state.connection === ConnectionState.Disconnecting) {
      if (this.disconnectRunning) {
        return;
      }
      this.desiredConnected = false;
      this.clearRetryTimer();
      this.retryAttempt = 0;
      this.intentSeq++;
      const retryOp = newOperationId('disc');
      this.activeOpId = retryOp;
      this.connectAckOpId = '';
      this.confirmDeadline = 0;
      const had = this.connectionMayExist || this.uiCoreOwned;
      void this.runDisconnectCleanup(retryOp, had);
      return;
    }
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.intentSeq++;
    const discOp = newOperationId('disc');
    this.activeOpId = discOp;
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.authorizingSince = 0;
    this.verifying = false;
    this.stopPolling();
    const had = this.connectionMayExist || this.uiCoreOwned || this.state.connection === ConnectionState.Connected;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Disconnecting;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = '';
    });
    void this.runDisconnectCleanup(discOp, had);
  }

  private async runDisconnectCleanup(discOp: string, hadConnection: boolean): Promise<void> {
    if (this.disconnectRunning) {
      return;
    }
    this.disconnectRunning = true;
    try {
      const ok = hadConnection ? await this.runCleanup(discOp) : true;
      if (!this.isOpCurrent(discOp)) {
        return;
      }
      if (!ok) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnecting;
          draft.connectionError = 'disconnect_failed';
        });
        this.showStoreToast('disconnect_failed', $r('app.string.toast_disconnect_failed'));
        return;
      }
      this.markDisconnectedState('');
      if (this.appInBackground && this.warmStarted) {
        this.releaseWarmForBackground();
      }
    } finally {
      this.disconnectRunning = false;
    }
  }

  private markDisconnectedState(errorCode: string): void {
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Disconnected;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = errorCode;
      this.markSelfOfflineIn(draft);
    });
  }

  private runCleanup(opId: string): Promise<boolean> {
    const previous = this.cleanupPromise;
    const task: Promise<boolean> = (async (): Promise<boolean> => {
      if (previous !== null) {
        try {
          await previous;
        } catch (error) {
          // 前一次清理失败由本次继续确认。
        }
      }
      return await this.performCleanup(opId);
    })();
    this.cleanupPromise = task.then((): void => {
    }, (): void => {
    });
    return task;
  }

  private async performCleanup(opId: string): Promise<boolean> {
    // UI 进程内的临时内核（缺地址会话刷新）由本次连接独占：取消/失败必须确认停稳并释放。
    if (this.uiCoreOwned) {
      let stoppedUi = false;
      try {
        stoppedUi = await NativeCore.stopAndWaitAsync();
      } catch (error) {
        stoppedUi = false;
      }
      if (!stoppedUi) {
        return false;
      }
      this.uiCoreOwned = false;
    }
    if (!this.connectionMayExist) {
      return true;
    }
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      this.connectionMayExist = false;
      return true;
    }
    const rpc = CoreRpc.getInstance();
    let connected = false;
    if (rpc.isConnected()) {
      connected = true;
    } else {
      try {
        await rpc.connect(ctx.filesDir);
        connected = true;
      } catch (error) {
        connected = false;
      }
    }
    if (!connected) {
      if ((await VpnController.requestStop(ctx)) === 'absent') {
        this.connectionMayExist = false;
        this.warmStarted = false;
        return true;
      }
      return false;
    }
    try {
      const reply = await rpc.request('disconnect', DISCONNECT_RPC_TIMEOUT_MS, {
        opId: opId,
        isCurrent: () => this.activeOpId === opId
      });
      if (reply === 'OK') {
        this.connectionMayExist = false;
        return true;
      }
      return false;
    } catch (error) {
      const msg = (error as Error).message;
      if (msg === 'not connected' || msg === 'socket closed') {
        await rpc.close();
        await VpnController.stop(ctx);
        return false;
      }
      return false;
    }
  }

  private scheduleRetry(): void {
    this.clearRetryTimer();
    if (!this.desiredConnected || !this.state.autoReconnect || this.cleanupPending ||
      this.state.loginStage !== LoginStage.SignedIn) {
      return;
    }
    if (this.retryAttempt >= RETRY_MAX_ATTEMPTS) {
      console.warn('[YMesh] auto reconnect attempts exhausted');
      return;
    }
    const delay = Math.min(RETRY_BASE_MS * Math.pow(2, this.retryAttempt), RETRY_MAX_MS);
    this.retryAttempt++;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = -1;
      this.tryReconnectIfNeeded();
    }, delay);
  }

  private clearRetryTimer(): void {
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
  }

  private tryReconnectIfNeeded(): boolean {
    if (this.pendingLoginConnect || !this.desiredConnected || !this.state.autoReconnect || this.cleanupPending || this.identityUnavailable() ||
      this.state.loginStage !== LoginStage.SignedIn || this.state.connection !== ConnectionState.Disconnected) {
      return false;
    }
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
    this.startConnection(false);
    return true;
  }

  // ---------- 连接状态轮询与确认 ----------

  private startPolling(runId: number, mode: string, opId: string): void {
    this.stopPolling();
    this.lastPhase = '';
    this.pollRunId = runId;
    this.pollMode = mode;
    this.pollOpId = opId;
    this.pollTimer = setInterval(() => {
      this.pollTick();
    }, POLL_INTERVAL_MS);
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    this.pollRunId = -1;
    this.pollMode = '';
    this.pollOpId = '';
  }

  private pollTick(): void {
    const runId = this.pollRunId;
    const mode = this.pollMode;
    if (runId < 0 || runId !== this.coreGeneration) {
      this.stopPolling();
      return;
    }
    if (mode === 'vpn') {
      this.pollVpn(runId);
      return;
    }
    if (mode === 'session') {
      this.pollSession(runId);
      return;
    }
    if (mode === 'browser') {
      this.pollBrowser(runId);
    }
  }

  private pollVpn(runId: number): void {
    if (runId !== this.coreGeneration) {
      this.stopPolling();
      return;
    }
    const op = this.pollOpId;
    if (op.length === 0 || op !== this.activeOpId) {
      this.stopPolling();
      return;
    }
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    const status = NativeCore.readStatusFile(ctx.filesDir);
    const now = Date.now();
    const phase = status.phase;
    if (phase !== this.lastPhase) {
      this.lastPhase = phase;
      console.info('[YMesh] vpn core phase=' + this.sanitizePhase(phase) + ' errorCode=' +
        this.errorCodeOf(status.error) + ' cached=' + (status.cached ? '1' : '0'));
    }
    if (this.state.connection === ConnectionState.Connecting) {
      // 授权中优先于确认超时：明确要求重新授权时进入宽限/过期路径，而不是当作网络超时重试。
      if (phase === 'authorizing' && status.session === op) {
        if (this.authorizingSince === 0) {
          this.authorizingSince = now;
        }
        if (now - this.authorizingSince >= ATTACH_AUTH_GRACE_MS) {
          void this.expireSession(op);
          return;
        }
        if (this.confirmDeadline > 0 && now > this.confirmDeadline + ATTACH_AUTH_GRACE_MS) {
          this.failConnect(op, 'timeout');
        }
        return;
      }
      const ackMatches = this.connectAckOpId === op;
      if (this.confirmDeadline > 0 && now > this.confirmDeadline) {
        this.failConnect(op, ackMatches ? 'timeout' : 'start_timeout');
        return;
      }
      if (phase === 'authorized' && status.cached && status.session === op && status.attached) {
        if (!this.state.connectionCached) {
          this.mutate((draft: MeshSnapshot): void => {
            draft.connectionCached = true;
          });
        }
        return;
      }
      if (!ackMatches) {
        return;
      }
      if (phase === 'authorized') {
        if (this.isStatusReadyForConfirm(status, op, now)) {
          this.confirmConnected(op, status);
        }
        return;
      }
      if (phase === 'error' && status.session === op) {
        const raw = this.errorCodeOf(status.error);
        this.failConnect(op, this.mapRawCoreError(raw));
        return;
      }
      return;
    }
    if (this.state.connection === ConnectionState.Connected) {
      if (this.state.connectionCached) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connectionCached = false;
        });
      }
      const opMatches = status.session === op && status.attached === true;
      if (phase === 'authorized' && opMatches) {
        if (status.stale !== this.state.connectionStale) {
          this.mutate((draft: MeshSnapshot): void => {
            draft.connectionStale = status.stale;
          });
        }
        const heartbeatFresh = status.heartbeatMs > 0 && status.heartbeatMs <= now + 5000 &&
          now - status.heartbeatMs <= HEARTBEAT_MAX_AGE_MS;
        const syncedStamp = this.statusSyncStamp(status);
        if (!status.cached && (status.updatedAtMs !== this.lastAppliedUpdatedAt ||
          syncedStamp !== this.lastAuthoritativeSyncAt || status.profileVerified !== this.accountVerified)) {
          this.applyAuthorizedUpdate(op, status);
        }
        if (!heartbeatFresh) {
          this.startVerify(op);
        }
        return;
      }
      if (phase === 'error' && status.session === op) {
        const raw = this.errorCodeOf(status.error);
        this.lostConnection(op, this.mapRawCoreError(raw));
        return;
      }
      this.startVerify(op);
    }
  }

  private isStatusReadyForConfirm(status: CoreStatus, op: string, now: number): boolean {
    if (status.phase !== 'authorized' || status.cached || status.stale) {
      return false;
    }
    if (status.session !== op || !status.attached) {
      return false;
    }
    if (status.updatedAtMs <= 0 || status.updatedAtMs > now + 5000 || now - status.updatedAtMs > STATUS_FRESH_MS) {
      return false;
    }
    if (status.heartbeatMs <= 0 || status.heartbeatMs > now + 5000 || now - status.heartbeatMs > HEARTBEAT_MAX_AGE_MS) {
      return false;
    }
    if (!isValidTunAddress(status.ipv4)) {
      return false;
    }
    return true;
  }

  private buildAccountFromStatus(status: CoreStatus): MeshAccount {
    const existing = this.state.account;
    const loginName = status.loginName.length > 0 || status.hostname.length > 0
      ? (status.loginName.length > 0 ? status.loginName : (status.hostname.length > 0 ? status.hostname : DEFAULT_HOSTNAME))
      : (existing !== null ? existing.loginName : DEFAULT_HOSTNAME);
    const displayName = status.displayName.length > 0 ? status.displayName : (existing !== null ? existing.displayName : '');
    const avatarUrl = status.avatarUrl.length > 0 ? status.avatarUrl : (existing !== null ? existing.avatarUrl : '');
    const tailnet = status.tailnet.length > 0 ? status.tailnet : (existing !== null ? existing.tailnet : '');
    return {
      loginName: loginName,
      displayName: displayName,
      avatarUrl: avatarUrl,
      tailnet: tailnet,
      loginMethod: existing !== null && existing.loginMethod.length > 0 ? existing.loginMethod : this.pendingLoginMethod
    };
  }

  private confirmConnected(op: string, status: CoreStatus): void {
    if (!this.isOpCurrent(op)) {
      return;
    }
    if (status.ipv4 !== this.tunAddress) {
      this.rebuildAfterAddressChange(op, status);
      return;
    }
    const account = this.buildAccountFromStatus(status);
    const devices = this.mapCoreDevices(status, op);
    const verifiedKey = status.profileVerified && status.loginName.length > 0 && status.tailnet.length > 0
      ? this.credentialKeyFor(status.loginName, status.tailnet) : '';
    const previous = this.state.account;
    const accountChanged = previous === null || previous.loginName !== account.loginName ||
      previous.displayName !== account.displayName || previous.avatarUrl !== account.avatarUrl ||
      previous.tailnet !== account.tailnet;
    this.confirmDeadline = 0;
    this.retryAttempt = 0;
    this.authorizingSince = 0;
    this.lastAppliedUpdatedAt = status.updatedAtMs;
    this.lastAuthoritativeSyncAt = this.statusSyncStamp(status);
    this.verifiedAccountKey = verifiedKey;
    this.accountVerified = verifiedKey.length > 0;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Connected;
      draft.connectionCached = false;
      draft.connectionStale = status.stale;
      draft.connectionError = '';
      draft.account = account;
      draft.devices = devices;
    });
    if (accountChanged || this.state.account === null) {
      void this.saveSession(account);
    }
    if (devices.length > 0) {
      void this.saveDeviceCache(account.loginName, account.tailnet, devices);
    }
    void this.saveAddressOwnership(status.ipv4, status.loginName, status.tailnet,
      status.selfNode !== null ? status.selfNode.id : '');
    const timing = status.connectTiming;
    if (timing !== undefined) {
      console.info('[YMesh] control registrationMs=' + timing.registrationMs + ' streamOpenMs=' + timing.streamOpenMs +
        ' firstMapMs=' + timing.firstMapMs + ' queryMs=' + (timing.queryMs === null ? 'skipped' : String(timing.queryMs)));
    }
    const confirmedAt = Date.now();
    console.info('[YMesh] connection confirmed totalMs=' + (confirmedAt - this.connectStartedAt) +
      ' confirmMs=' + (confirmedAt - this.connectAckAt));
    void this.refreshCredentialsForAccount(status.loginName, status.tailnet, verifiedKey);
  }

  private applyAuthorizedUpdate(op: string, status: CoreStatus): void {
    if (!this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
      return;
    }
    if (status.updatedAtMs <= 0 || status.updatedAtMs > Date.now() || status.cached) {
      this.lastAuthoritativeSyncAt = 0;
      this.verifiedAccountKey = '';
      this.accountVerified = false;
      return;
    }
    if (status.ipv4.length > 0 && status.ipv4 !== this.tunAddress) {
      if (isValidTunAddress(status.ipv4)) {
        this.rebuildAfterAddressChange(op, status);
      }
      return;
    }
    const updateTime = status.updatedAtMs;
    this.lastAppliedUpdatedAt = updateTime;
    const peerStamp = this.statusSyncStamp(status);
    this.lastAuthoritativeSyncAt = peerStamp;
    const account = this.buildAccountFromStatus(status);
    const devices = this.mapCoreDevices(status, op);
    const previous = this.state.account;
    const verifiedPrev = this.verifiedAccountKey;
    const verifiedKey = status.profileVerified && status.loginName.length > 0 && status.tailnet.length > 0
      ? this.credentialKeyFor(status.loginName, status.tailnet) : '';
    this.verifiedAccountKey = verifiedKey;
    this.accountVerified = verifiedKey.length > 0;
    const accountChanged = previous === null || previous.loginName !== account.loginName ||
      previous.displayName !== account.displayName || previous.avatarUrl !== account.avatarUrl ||
      previous.tailnet !== account.tailnet;
    const devicesChanged = this.deviceSignature(devices) !== this.deviceSignature(this.state.devices);
    let syncChanged = devices.length !== this.state.devices.length;
    if (!syncChanged) {
      for (let i = 0; i < devices.length; i++) {
        if (devices[i].id !== this.state.devices[i].id || devices[i].syncedAt !== this.state.devices[i].syncedAt) {
          syncChanged = true;
          break;
        }
      }
    }
    if (devicesChanged || syncChanged || accountChanged || status.stale !== this.state.connectionStale) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.connectionStale = status.stale;
        if (accountChanged) {
          draft.account = account;
        }
        if (devicesChanged || syncChanged) {
          draft.devices = devices;
        }
      });
    }
    if (devicesChanged && devices.length > 0) {
      void this.saveDeviceCache(account.loginName, account.tailnet, devices);
    }
    if (previous !== null && (previous.loginName !== account.loginName || previous.tailnet !== account.tailnet)) {
      this.sessionEpoch++;
      this.clearCredentialUsage();
      void this.saveAddressOwnership(status.ipv4, status.loginName, status.tailnet,
        status.selfNode !== null ? status.selfNode.id : '');
    }
    if (accountChanged) {
      void this.saveSession(account);
    }
    if (accountChanged || verifiedKey !== verifiedPrev || verifiedKey.length === 0) {
      void this.refreshCredentialsForAccount(status.loginName, status.tailnet, verifiedKey);
    }
  }

  private rebuildAfterAddressChange(op: string, status: CoreStatus): void {
    if (!this.isOpCurrent(op)) {
      return;
    }
    const newAddress = status.ipv4;
    if (!isValidTunAddress(newAddress)) {
      this.failConnect(op, 'address');
      return;
    }
    this.tunAddress = newAddress;
    void this.saveAddressOwnership(newAddress, status.loginName, status.tailnet,
      status.selfNode !== null ? status.selfNode.id : '');
    this.intentSeq++;
    const discOp = newOperationId('disc');
    this.activeOpId = discOp;
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.stopPolling();
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Disconnecting;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = '';
    });
    void (async (): Promise<void> => {
      const ok = this.connectionMayExist ? await this.runCleanup(discOp) : true;
      if (!this.isOpCurrent(discOp)) {
        return;
      }
      if (!ok) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnecting;
          draft.connectionError = 'disconnect_failed';
        });
        this.showStoreToast('disconnect_failed', $r('app.string.toast_disconnect_failed'));
        return;
      }
      this.markDisconnectedState('');
      this.retryAttempt = 0;
      // 地址迁移属于已连接会话的安全重建，不受自动重连偏好影响；用户主动断开后 desiredConnected=false。
      if (this.desiredConnected && !this.cleanupPending && this.state.loginStage === LoginStage.SignedIn) {
        this.startConnection(false);
      }
    })();
  }

  private startVerify(op: string): void {
    if (this.verifying) {
      return;
    }
    if (!this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
      return;
    }
    this.verifying = true;
    void this.runVerify(op);
  }

  private async runVerify(op: string): Promise<void> {
    const ctx = this.abilityContext;
    try {
      if (ctx === undefined || !this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
        return;
      }
      const before = NativeCore.readStatusFile(ctx.filesDir);
      const baseHeartbeat = before.heartbeatMs;
      const baseUpdated = before.updatedAtMs;
      const rpc = CoreRpc.getInstance();
      try {
        if (!rpc.isConnected()) {
          await rpc.connect(ctx.filesDir);
        }
      } catch (error) {
        if (this.isOpCurrent(op) && this.state.connection === ConnectionState.Connected) {
          this.lostConnection(op, 'extension_lost');
        }
        return;
      }
      if (!this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
        return;
      }
      let alive = false;
      try {
        const ping = await rpc.request('ping', 1500, { isCurrent: () => this.isOpCurrent(op) });
        alive = ping === 'OK';
      } catch (error) {
        alive = false;
      }
      if (!alive) {
        if (this.isOpCurrent(op) && this.state.connection === ConnectionState.Connected) {
          this.lostConnection(op, 'extension_lost');
        }
        return;
      }
      let refreshOk = false;
      try {
        const reply = await rpc.request('refresh', 1500, { isCurrent: () => this.isOpCurrent(op) });
        refreshOk = reply === 'OK';
      } catch (error) {
        refreshOk = false;
      }
      if (!this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
        return;
      }
      if (!refreshOk) {
        this.lostConnection(op, 'core_lost');
        return;
      }
      const waitStart = Date.now();
      let observed = false;
      let latest: CoreStatus = NativeCore.readStatusFile(ctx.filesDir);
      while (Date.now() - waitStart < VERIFY_WAIT_MAX_MS) {
        await this.wait(VERIFY_STEP_MS);
        if (!this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
          return;
        }
        latest = NativeCore.readStatusFile(ctx.filesDir);
        if (latest.heartbeatMs > baseHeartbeat || latest.updatedAtMs > baseUpdated) {
          observed = true;
          break;
        }
      }
      if (!observed) {
        this.lostConnection(op, 'core_lost');
        return;
      }
      if (latest.phase === 'authorized' && latest.attached && latest.session === op && latest.heartbeatMs > 0) {
        if (latest.stale !== this.state.connectionStale) {
          this.mutate((draft: MeshSnapshot): void => {
            draft.connectionStale = latest.stale;
          });
        }
        const latestStamp = this.statusSyncStamp(latest);
        if (!latest.cached && (latest.updatedAtMs !== this.lastAppliedUpdatedAt ||
          latestStamp !== this.lastAuthoritativeSyncAt || latest.profileVerified !== this.accountVerified)) {
          this.applyAuthorizedUpdate(op, latest);
        }
        return;
      }
      if (latest.phase === 'error' && latest.session === op) {
        this.lostConnection(op, this.mapRawCoreError(this.errorCodeOf(latest.error)));
        return;
      }
      this.lostConnection(op, 'session_lost');
    } finally {
      this.verifying = false;
    }
  }

  private lostConnection(op: string, rawCode: string): void {
    if (!this.isOpCurrent(op) || this.state.connection !== ConnectionState.Connected) {
      return;
    }
    this.intentSeq++;
    const discOp = newOperationId('disc');
    this.activeOpId = discOp;
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.stopPolling();
    this.verifying = false;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Disconnecting;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = this.connectErrorCode(rawCode);
    });
    void (async (): Promise<void> => {
      const ok = await this.runCleanup(discOp);
      if (!this.isOpCurrent(discOp)) {
        return;
      }
      if (!ok) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnecting;
          draft.connectionError = 'disconnect_failed';
        });
        this.showStoreToast('disconnect_failed', $r('app.string.toast_disconnect_failed'));
        return;
      }
      this.retryAttempt = 0;
      this.markDisconnectedState(this.connectErrorCode(rawCode));
      this.showStoreToast('core_lost', $r('app.string.toast_connection_lost'));
      if (this.desiredConnected && this.state.autoReconnect) {
        this.scheduleRetry();
      }
    })();
  }

  private pollSession(runId: number): void {
    if (runId !== this.coreGeneration) {
      this.stopPolling();
      return;
    }
    const op = this.pollOpId;
    if (op.length === 0 || !this.isOpCurrent(op)) {
      this.stopPolling();
      return;
    }
    if (this.confirmDeadline > 0 && Date.now() >= this.confirmDeadline) {
      this.stopPolling();
      this.failConnect(op, 'timeout');
      return;
    }
    const status = NativeCore.status();
    const phase = status.phase;
    if (phase !== this.lastPhase) {
      this.lastPhase = phase;
      console.info('[YMesh] session core phase=' + this.sanitizePhase(phase) + ' errorCode=' + this.errorCodeOf(status.error));
    }
    if (phase === 'authorized') {
      if (status.cached || status.updatedAtMs <= 0 || Date.now() - status.updatedAtMs > STATUS_FRESH_MS) {
        return;
      }
      if (!isValidTunAddress(status.ipv4)) {
        this.failConnect(op, 'address');
        return;
      }
      this.stopPolling();
      void this.handoffSessionForConnect(runId, op, status);
      return;
    }
    if (phase === 'authorizing') {
      this.stopPolling();
      this.redirectToLoginForAuth(op);
      return;
    }
    if (phase === 'error') {
      this.stopPolling();
      const raw = this.mapRawCoreError(this.errorCodeOf(status.error));
      this.failConnect(op, raw);
    }
  }

  private redirectToLoginForAuth(op: string): void {
    if (!this.isOpCurrent(op)) {
      return;
    }
    this.intentSeq++;
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.activeOpId = '';
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.verifying = false;
    this.sessionEpoch++;
    this.accountConfirmSeq++;
    void NativeCore.stopAndWaitAsync();
    this.uiCoreOwned = false;
    void this.clearSession();
    this.tunAddress = '';
    this.tunAddressOwner = '';
    this.tunAddressNode = '';
    void this.saveString(KEY_TUN_ADDRESS, '');
    this.clearCredentialUsage();
    this.accountVerified = false;
    this.verifiedAccountKey = '';
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedOut;
      draft.connection = ConnectionState.Disconnected;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.account = null;
      draft.devices = [];
      draft.authUrl = '';
      draft.loginError = 'session_expired';
      draft.apiConfigured = false;
      draft.apiStored = this.apiStored;
      draft.apiIssue = '';
    });
  }

  private async handoffSessionForConnect(runId: number, opId: string, status: CoreStatus): Promise<void> {
    const lock = await this.acquireIdentityLock();
    try {
      if (!this.isOpCurrent(opId) || this.state.connection !== ConnectionState.Connecting) {
        return;
      }
      const current = NativeCore.status();
      const expected = this.currentAccountKey();
      const actual = this.credentialKeyFor(current.loginName, current.tailnet);
      if (runId !== this.coreGeneration || current.phase !== 'authorized' || current.cached || current.stale ||
        current.updatedAtMs <= 0 || current.updatedAtMs > Date.now() || Date.now() - current.updatedAtMs > STATUS_FRESH_MS ||
        !current.profileVerified || actual.length === 0 || (expected.length > 0 && actual !== expected) ||
        !isValidTunAddress(current.ipv4) || current.selfNode === null || status.selfNode === null ||
        !isSafeIdText(current.selfNode.id, 128) || current.selfNode.id !== status.selfNode.id ||
        current.ipv4 !== current.selfNode.ipv4 || current.tailnet !== current.selfNode.tailnet) {
        this.failConnect(opId, 'timeout');
        return;
      }
      const stopped = await NativeCore.stopAndWaitAsync();
      if (!this.isOpCurrent(opId)) {
        return;
      }
      if (!stopped) {
        this.failConnect(opId, 'core_stop');
        return;
      }
      this.uiCoreOwned = false;
      await CoreRpc.getInstance().close();
      if (!this.isOpCurrent(opId)) {
        return;
      }
      const account = this.buildAccountFromStatus(current);
      const devices = this.mapCoreDevices(current);
      this.tunAddress = current.ipv4;
      this.tunHostname = this.validHostname();
      const rec = await this.loadCredentialRecord();
      if (!this.isOpCurrent(opId)) {
        return;
      }
      const verifiedKey = current.profileVerified && current.loginName.length > 0 && current.tailnet.length > 0
        ? this.credentialKeyFor(current.loginName, current.tailnet) : '';
      const decision = this.computeCredentialDecision(rec, verifiedKey);
      this.storeCredentialMemory(decision);
      this.verifiedAccountKey = verifiedKey;
      this.accountVerified = verifiedKey.length > 0;
      this.sessionEpoch++;
      this.lastAuthoritativeSyncAt = this.statusSyncStamp(current);
      this.lastAppliedUpdatedAt = current.updatedAtMs;
      this.mutate((draft: MeshSnapshot): void => {
        draft.account = account;
        draft.devices = devices;
        draft.apiConfigured = decision.configured;
        draft.apiIssue = decision.issue;
        draft.apiStored = decision.stored;
        draft.connectionError = '';
      });
      void this.saveSession(account);
      void this.saveAddressOwnership(this.tunAddress, current.loginName, current.tailnet,
        current.selfNode !== null ? current.selfNode.id : '');
      void this.saveString(KEY_TUN_HOSTNAME, this.tunHostname);
      if (devices.length > 0) {
        void this.saveDeviceCache(account.loginName, account.tailnet, devices);
      }
      this.launchVpnConnect(opId);
    } finally {
      lock();
    }
  }

  // ---------- 登录 ----------

  private pollBrowser(runId: number): void {
    if (runId !== this.coreGeneration) {
      this.stopPolling();
      return;
    }
    if (this.authDeadline > 0 && Date.now() > this.authDeadline) {
      this.cancelBrowserInternal('timeout');
      return;
    }
    const status = NativeCore.status();
    const phase = status.phase;
    if (phase !== this.lastPhase) {
      this.lastPhase = phase;
      console.info('[YMesh] browser core phase=' + this.sanitizePhase(phase) + ' errorCode=' + this.errorCodeOf(status.error));
    }
    if (phase === 'authorizing') {
      if (status.authUrl.length > 0) {
        const parsed: ParsedAuthUrl | null = parseAuthUrl(status.authUrl);
        if (parsed === null) {
          if (this.state.loginError !== 'invalid_url' || this.state.authUrl.length > 0) {
            this.mutate((draft: MeshSnapshot): void => {
              draft.authUrl = '';
              draft.loginError = 'invalid_url';
            });
          }
          return;
        }
        if (this.state.authUrl !== parsed.url || (this.state.loginError === 'invalid_url' ||
          this.state.loginError === 'open_link')) {
          this.mutate((draft: MeshSnapshot): void => {
            draft.authUrl = parsed.url;
            if (draft.loginError === 'invalid_url' || draft.loginError === 'open_link') {
              draft.loginError = '';
            }
          });
        }
        if (this.openedAuthUrl !== parsed.url) {
          this.openedAuthUrl = parsed.url;
          void this.openParsedAuthUrl(parsed.url);
        }
      }
      return;
    }
    if (phase === 'authorized') {
      if (status.cached || status.updatedAtMs <= 0 || Date.now() - status.updatedAtMs > STATUS_FRESH_MS) {
        return;
      }
      if (this.appInBackground) {
        // 继续保留认证轮询和身份，等用户从第三方登录页手动回到应用。
        return;
      }
      void this.enterVpnAfterUiAuth(runId, this.pendingLoginMethod, status);
      return;
    }
    if (phase === 'error') {
      const raw = this.errorCodeOf(status.error);
      const code = raw === 'identity_store' ? 'identity_store' : (raw === 'authkey_rejected' ? 'authkey_rejected' :
        (raw === 'network' || raw === 'connection_reset' ? 'network' : (raw === 'timeout' ? 'timeout' : 'failed')));
      this.stopPolling();
      this.stopBackgroundTaskOnly();
      this.coreGeneration++;
      NativeCore.stop();
      void this.saveString(KEY_LAST_ERROR, raw);
      this.openedAuthUrl = '';
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginStage = LoginStage.SignedOut;
        draft.authUrl = '';
        draft.loginError = code;
      });
    }
  }

  private cancelBrowserInternal(code: string): void {
    if (this.state.loginStage !== LoginStage.AwaitingBrowser) {
      return;
    }
    this.coreGeneration++;
    this.stopPolling();
    NativeCore.stop();
    this.openedAuthUrl = '';
    this.authDeadline = 0;
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedOut;
      draft.authUrl = '';
      draft.loginError = code;
    });
  }

  /** 仅打开经过验证的官方 HTTPS 授权链接；返回是否已交给系统浏览器。 */
  private async openParsedAuthUrl(url: string): Promise<boolean> {
    const parsed = parseAuthUrl(url);
    if (parsed === null) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'invalid_url';
      });
      return false;
    }
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'open_link';
      });
      return false;
    }
    try {
      await ctx.openLink(parsed.url);
      if (this.state.loginError === 'open_link' || this.state.loginError === 'invalid_url') {
        this.mutate((draft: MeshSnapshot): void => {
          draft.loginError = '';
        });
      }
      return true;
    } catch (error) {
      console.warn('[YMesh] open auth link failed');
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'open_link';
      });
      return false;
    }
  }

  openAuthExternally(): Promise<boolean> {
    const url = this.state.authUrl;
    if (parseAuthUrl(url) === null) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'invalid_url';
      });
      return Promise.resolve(false);
    }
    return this.openParsedAuthUrl(url);
  }

  startBrowserAuth(): void {
    if (this.state.loginStage !== LoginStage.SignedOut || this.identityUnavailable()) {
      return;
    }
    if (this.cleanupPending) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'cleanup_pending';
      });
      return;
    }
    if (this.abilityContext === undefined) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'bridge';
      });
      return;
    }
    this.openedAuthUrl = '';
    this.pendingLoginMethod = 'browser';
    this.authDeadline = Date.now() + AUTH_TOTAL_TIMEOUT_MS;
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.AwaitingBrowser;
      draft.authUrl = '';
      draft.loginError = '';
    });
    const runId = this.beginCoreRun('');
    this.startPolling(runId, 'browser', '');
  }

  cancelBrowserAuth(): void {
    if (this.state.loginStage !== LoginStage.AwaitingBrowser) {
      return;
    }
    this.cancelBrowserInternal('');
  }

  cancelAuthKeyLogin(): void {
    if (this.pendingLoginMethod === 'authkey' && this.state.loginStage === LoginStage.SignedOut) {
      this.coreGeneration++;
      this.stopPolling();
      NativeCore.stop();
    }
  }

  async signInWithAuthKey(key: string): Promise<SignInOutcome> {
    if (this.identityUnavailable() || this.state.loginStage !== LoginStage.SignedOut) {
      return { ok: false, message: 'failed' };
    }
    const trimmed = key.trim();
    if (trimmed.length === 0) {
      return { ok: false, message: 'empty' };
    }
    if (trimmed.length > 1024 || !/^tskey-auth-[!-~]+$/.test(trimmed)) {
      return { ok: false, message: 'format' };
    }
    if (this.cleanupPending) {
      return { ok: false, message: 'cleanup_pending' };
    }
    if (this.abilityContext === undefined) {
      return { ok: false, message: 'failed' };
    }
    this.pendingLoginMethod = 'authkey';
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginError = '';
    });
    const runId = this.beginCoreRun(trimmed);
    const deadline = Date.now() + AUTH_KEY_TIMEOUT_MS;
    while (Date.now() < deadline) {
      await this.wait(300);
      if (runId !== this.coreGeneration) {
        return { ok: false, message: 'cancelled' };
      }
      const status = NativeCore.status();
      if (status.phase === 'authorized') {
        if (status.cached || status.updatedAtMs <= 0 || Date.now() - status.updatedAtMs > STATUS_FRESH_MS) {
          continue;
        }
        const handed = await this.enterVpnAfterUiAuth(runId, 'authkey', status);
        if (handed) {
          return { ok: true, message: '' };
        }
        const last = this.state.loginError;
        if (last === 'network') {
          return { ok: false, message: 'network' };
        }
        if (last === 'timeout') {
          return { ok: false, message: 'timeout' };
        }
        return { ok: false, message: 'failed' };
      }
      if (status.phase === 'error') {
        this.coreGeneration++;
        this.stopPolling();
        this.stopBackgroundTaskOnly();
        NativeCore.stop();
        const raw = this.errorCodeOf(status.error);
        void this.saveString(KEY_LAST_ERROR, raw);
        if (raw === 'identity_store') {
          return { ok: false, message: 'identity_store' };
        }
        if (raw === 'authkey_rejected') {
          return { ok: false, message: 'rejected' };
        }
        if (raw === 'network' || raw === 'connection_reset') {
          return { ok: false, message: 'network' };
        }
        if (raw === 'timeout') {
          return { ok: false, message: 'timeout' };
        }
        return { ok: false, message: 'failed' };
      }
    }
    this.coreGeneration++;
    NativeCore.stop();
    return { ok: false, message: 'timeout' };
  }

  /** UI 进程内核授权成功后，停稳内核并把会话交给扩展；随后统一走 startConnection 建立连接。 */
  private currentLoginStage(): LoginStage {
    return this.state.loginStage;
  }

  private handoffStageMatches(method: string): boolean {
    if (method === 'authkey') {
      return this.state.loginStage === LoginStage.SignedOut;
    }
    return this.state.loginStage === LoginStage.AwaitingBrowser;
  }

  private async enterVpnAfterUiAuth(runId: number, method: string, status: CoreStatus): Promise<boolean> {
    if (runId !== this.coreGeneration || !this.handoffStageMatches(method) ||
      this.cleanupPending) {
      return false;
    }
    if (!isValidTunAddress(status.ipv4) || status.selfNode === null || !isSafeIdText(status.selfNode.id, 128) ||
      status.selfNode.ipv4 !== status.ipv4 || status.selfNode.tailnet !== status.tailnet ||
      status.stale || status.updatedAtMs > Date.now()) {
      this.stopPolling();
      this.coreGeneration++;
      NativeCore.stop();
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginStage = LoginStage.SignedOut;
        draft.authUrl = '';
        draft.loginError = 'failed';
      });
      return false;
    }
    this.pendingLoginMethod = method;
    this.stopPolling();
    const lock = await this.acquireIdentityLock();
    try {
      if (runId !== this.coreGeneration || !this.handoffStageMatches(method) ||
        this.cleanupPending) {
        return false;
      }
      const stopped = await NativeCore.stopAndWaitAsync();
      if (runId !== this.coreGeneration || !this.handoffStageMatches(method)) {
        return false;
      }
      if (!stopped) {
        NativeCore.stop();
        this.mutate((draft: MeshSnapshot): void => {
          draft.loginStage = LoginStage.SignedOut;
          draft.authUrl = '';
          draft.loginError = 'failed';
        });
        return false;
      }
      await CoreRpc.getInstance().close();
      if (runId !== this.coreGeneration || !this.handoffStageMatches(method)) {
        return false;
      }
      const existing = this.state.account;
      const loginName = status.loginName.length > 0 || status.hostname.length > 0
        ? (status.loginName.length > 0 ? status.loginName : (status.hostname.length > 0 ? status.hostname : DEFAULT_HOSTNAME))
        : (existing !== null ? existing.loginName : DEFAULT_HOSTNAME);
      const displayName = status.displayName.length > 0 ? status.displayName : (existing !== null ? existing.displayName : '');
      const avatarUrl = status.avatarUrl.length > 0 ? status.avatarUrl : (existing !== null ? existing.avatarUrl : '');
      const tailnet = status.tailnet.length > 0 ? status.tailnet : (existing !== null ? existing.tailnet : '');
      const account: MeshAccount = {
        loginName: loginName,
        displayName: displayName,
        avatarUrl: avatarUrl,
        tailnet: tailnet,
        loginMethod: method
      };
      const devices = this.mapCoreDevices(status);
      this.tunAddress = status.ipv4;
      this.tunHostname = this.validHostname();
      const rec = await this.loadCredentialRecord();
      if (runId !== this.coreGeneration || !this.handoffStageMatches(method)) {
        return false;
      }
      const verifiedKey = status.profileVerified && status.loginName.length > 0 && status.tailnet.length > 0
        ? this.credentialKeyFor(status.loginName, status.tailnet) : '';
      const decision = this.computeCredentialDecision(rec, verifiedKey);
      this.storeCredentialMemory(decision);
      this.verifiedAccountKey = verifiedKey;
      this.accountVerified = verifiedKey.length > 0;
      this.sessionEpoch++;
      this.lastAuthoritativeSyncAt = 0;
      this.lastAppliedUpdatedAt = 0;
      this.openedAuthUrl = '';
      this.authDeadline = 0;
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginStage = LoginStage.SignedIn;
        draft.connection = ConnectionState.Disconnected;
        draft.connectionCached = false;
        draft.connectionStale = false;
        draft.connectionError = '';
        draft.account = account;
        draft.devices = devices;
        draft.authUrl = '';
        draft.loginError = '';
        draft.apiConfigured = decision.configured;
        draft.apiIssue = decision.issue;
        draft.apiStored = decision.stored;
      });
      await this.saveSession(account);
      await this.writeBoolChecked(KEY_CLEANUP_PENDING, false);
      await this.saveAddressOwnership(status.ipv4, status.loginName, status.tailnet,
        status.selfNode !== null ? status.selfNode.id : '');
      await this.saveString(KEY_TUN_HOSTNAME, this.tunHostname);
      if (devices.length > 0) {
        await this.saveDeviceCache(loginName, tailnet, devices);
      }
    } finally {
      lock();
    }
    // 登录后同样设置连接意图并统一走 startConnection，保证首次登录后掉线可自动重连。
    if (this.currentLoginStage() === LoginStage.SignedIn && !this.cleanupPending) {
      this.desiredConnected = true;
      this.retryAttempt = 0;
      if (this.appInBackground) {
        // 持久化身份期间用户再次离开：首次连接等前台，不受自动重连开关影响。
        this.pendingLoginConnect = true;
      } else {
        this.startConnection(true);
      }
      return true;
    }
    return false;
  }

  async signOut(forgetIdentity: boolean = false): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return false;
    }
    const lock = await this.acquireIdentityLock();
    try {
      this.sessionEpoch++;
      this.pendingLoginConnect = false;
      this.desiredConnected = false;
      this.clearRetryTimer();
      this.retryAttempt = 0;
      this.intentSeq++;
      this.stopPolling();
      this.connectAckOpId = '';
      this.confirmDeadline = 0;
      this.verifying = false;
      this.accountConfirmSeq++;
      // 等待在途凭据任务感知会话代次变化并完成回滚，避免退出后迟到写入重新启用配置。
      await this.credentialQueue;
      const bgStopped = await this.stopBackgroundConfirmed();
      const released = await this.releaseWarmCore();
      if (!bgStopped || !released) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = this.connectionMayExist ? ConnectionState.Disconnecting : ConnectionState.Disconnected;
          draft.connectionCached = false;
          draft.connectionStale = this.connectionMayExist;
          draft.connectionError = 'signout_failed';
          if (!this.connectionMayExist) {
            this.markSelfOfflineIn(draft);
          }
        });
        return false;
      }
      await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
      const ok = await NativeCore.logoutAsync(ctx.filesDir, forgetIdentity);
      if (!ok) {
        this.cleanupPending = true;
        const flagOk = await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
        const cleared = await this.clearSession();
        this.resetSessionState(true, 'cleanup_pending');
        return false;
      }
      const cleared = await this.clearSession();
      const flagOk = cleared ? await this.writeBoolChecked(KEY_CLEANUP_PENDING, false) : false;
      if (!cleared || !flagOk) {
        this.cleanupPending = true;
        await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
        this.resetSessionState(true, 'cleanup_pending');
        return false;
      }
      this.cleanupPending = false;
      this.resetSessionState(false, '');
      return true;
    } finally {
      lock();
    }
  }

  /** 用户已退出时也可以明确清除持久化机器身份，不要求先加入网络。 */
  async resetSignedOutIdentity(): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined || this.state.loginStage !== LoginStage.SignedOut || this.cleanupPending ||
      this.identityUnavailable()) {
      return false;
    }
    const lock = await this.acquireIdentityLock();
    try {
      if (this.state.loginStage !== LoginStage.SignedOut || this.cleanupPending) {
        return false;
      }
      this.coreGeneration++;
      this.stopPolling();
      await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
      const ok = await NativeCore.logoutAsync(ctx.filesDir, true);
      const cleared = await this.clearSession();
      const flagOk = ok && cleared && await this.writeBoolChecked(KEY_CLEANUP_PENDING, false);
      if (!flagOk) {
        this.cleanupPending = true;
        await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
        this.resetSessionState(true, 'cleanup_pending');
        return false;
      }
      this.cleanupPending = false;
      this.resetSessionState(false, '');
      return true;
    } finally {
      lock();
    }
  }

  private resetSessionState(cleanupPending: boolean, loginError: string): void {
    this.pendingLoginConnect = false;
    this.sessionEpoch++;
    this.accountConfirmSeq++;
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.intentSeq++;
    this.activeOpId = '';
    this.connectAckOpId = '';
    this.confirmDeadline = 0;
    this.connectionMayExist = false;
    this.warmStarted = false;
    this.uiCoreOwned = false;
    this.tunAddress = '';
    this.tunAddressOwner = '';
    this.tunAddressNode = '';
    this.openedAuthUrl = '';
    this.authDeadline = 0;
    this.lastAuthoritativeSyncAt = 0;
    this.lastAppliedUpdatedAt = 0;
    this.deviceOperations.clear();
    this.accountVerified = false;
    this.verifiedAccountKey = '';
    this.clearCredentialUsage();
    this.apiBindingKey = '';
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedOut;
      draft.connection = ConnectionState.Disconnected;
      draft.connectionCached = false;
      draft.connectionStale = false;
      draft.connectionError = '';
      draft.account = null;
      draft.devices = [];
      draft.authUrl = '';
      draft.loginError = loginError;
      draft.cleanupPending = cleanupPending;
      draft.apiConfigured = false;
      draft.apiIssue = '';
      draft.apiStored = this.apiStored;
    });
  }

  async retryPendingCleanup(): Promise<boolean> {
    if (!this.cleanupPending) {
      return true;
    }
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return false;
    }
    const lock = await this.acquireIdentityLock();
    try {
      if (!this.cleanupPending) {
        return true;
      }
      this.sessionEpoch++;
      this.accountConfirmSeq++;
      await this.credentialQueue;
      const bgStopped = await this.stopBackgroundConfirmed();
      const released = await this.releaseWarmCore();
      if (!bgStopped || !released) {
        return false;
      }
      await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
      const ok = await NativeCore.logoutAsync(ctx.filesDir);
      if (!ok) {
        return false;
      }
      const cleared = await this.clearSession();
      const flagOk = cleared ? await this.writeBoolChecked(KEY_CLEANUP_PENDING, false) : false;
      if (!cleared || !flagOk) {
        this.cleanupPending = true;
        await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
        return false;
      }
      this.cleanupPending = false;
      this.mutate((draft: MeshSnapshot): void => {
        draft.cleanupPending = false;
        draft.loginError = '';
        draft.loginStage = LoginStage.SignedOut;
        draft.connection = ConnectionState.Disconnected;
        draft.connectionCached = false;
        draft.connectionStale = false;
        draft.authUrl = '';
      });
      return true;
    } finally {
      lock();
    }
  }

  private async expireSession(opId: string): Promise<void> {
    if (!this.isOpCurrent(opId)) {
      return;
    }
    const lock = await this.acquireIdentityLock();
    let pendingCleanup = false;
    try {
      if (!this.isOpCurrent(opId)) {
        return;
      }
      this.sessionEpoch++;
      this.pendingLoginConnect = false;
      this.desiredConnected = false;
      this.clearRetryTimer();
      this.retryAttempt = 0;
      this.intentSeq++;
      this.stopPolling();
      this.connectAckOpId = '';
      this.confirmDeadline = 0;
      this.accountConfirmSeq++;
      await this.credentialQueue;
      const bgStopped = await this.stopBackgroundConfirmed();
      const released = await this.releaseWarmCore();
      const ctx = this.abilityContext;
      let ok = false;
      if (bgStopped && released && ctx !== undefined) {
        await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
        ok = await NativeCore.logoutAsync(ctx.filesDir);
      }
      const cleared = await this.clearSession();
      if (!ok || !cleared) {
        pendingCleanup = true;
        this.cleanupPending = true;
        await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
      } else {
        const flagOk = await this.writeBoolChecked(KEY_CLEANUP_PENDING, false);
        if (!flagOk) {
          pendingCleanup = true;
          this.cleanupPending = true;
          await this.writeBoolChecked(KEY_CLEANUP_PENDING, true);
        } else {
          this.cleanupPending = false;
        }
      }
      this.resetSessionState(pendingCleanup, 'session_expired');
    } finally {
      lock();
    }
  }

  // ---------- 连接控制（公开） ----------

  setConnected(connect: boolean): void {
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending || this.identityUnavailable()) {
      return;
    }
    if (!connect) {
      this.disconnectCore();
      return;
    }
    if (this.state.connection !== ConnectionState.Disconnected) {
      return;
    }
    this.retryAttempt = 0;
    this.desiredConnected = true;
    this.startConnection(true);
  }

  cancelConnect(): void {
    if (this.state.connection !== ConnectionState.Connecting) {
      return;
    }
    this.disconnectCore();
  }

  private stopBackgroundTaskOnly(): void {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    void backgroundKeeper.stop(ctx);
  }

  /** UIAbility 生命周期结束：注销系统连续任务监听，避免泄漏或重复注册。 */
  onAppDestroyed(): void {
    backgroundKeeper.setOnSystemCancel(null);
    backgroundKeeper.unbind();
  }

  // ---------- 连接选项 ----------

  setAutoReconnect(enabled: boolean): void {
    if (this.state.autoReconnect === enabled) {
      return;
    }
    this.mutate((draft: MeshSnapshot): void => {
      draft.autoReconnect = enabled;
    });
    if (!enabled) {
      this.clearRetryTimer();
    }
    void this.saveBool(KEY_AUTO_RECONNECT, enabled);
  }

  setBackgroundKeepAlive(enabled: boolean): void {
    if (this.state.backgroundKeepAlive === enabled) {
      return;
    }
    this.backgroundTaskSuppressed = false;
    this.mutate((draft: MeshSnapshot): void => {
      draft.backgroundKeepAlive = enabled;
    });
    if (!enabled) {
      this.stopBackgroundTaskOnly();
    }
    this.syncBackgroundTask();
    void this.saveBool(KEY_KEEP_ALIVE, enabled);
  }

  // ---------- 外观与语言 ----------

  setAppearance(value: string): void {
    const appearance = normalizeAppearance(value);
    if (this.state.appearance === appearance) {
      return;
    }
    if (this.abilityContext !== undefined) {
      const ctx = this.abilityContext;
      applyColorMode(ctx.getApplicationContext(), appearance);
      applySystemBarsForContext(ctx, appearance);
      setTimeout(() => {
        applySystemBarsForContext(ctx, appearance);
      }, 220);
    }
    this.mutate((draft: MeshSnapshot): void => {
      draft.appearance = appearance;
    });
    void this.saveString(KEY_APPEARANCE, appearance);
  }

  setLanguage(value: string): void {
    const language = normalizeLanguage(value);
    if (this.state.language === language) {
      return;
    }
    const appContext = this.abilityContext !== undefined ? this.abilityContext.getApplicationContext() : undefined;
    if (appContext !== undefined) {
      applyLanguage(appContext, language);
    } else {
      AppStorage.setOrCreate<string>('appLanguage', language);
    }
    this.mutate((draft: MeshSnapshot): void => {
      draft.language = language;
      if (draft.account !== null) {
        draft.account = {
          loginName: draft.account.loginName,
          displayName: draft.account.displayName,
          avatarUrl: draft.account.avatarUrl,
          tailnet: draft.account.tailnet,
          loginMethod: draft.account.loginMethod
        };
      }
      if (draft.devices.length > 0) {
        const nowLabel = this.resourceLabel($r('app.string.device_seen_now'));
        const updated: MeshDevice[] = [];
        for (let i = 0; i < draft.devices.length; i++) {
          const item = draft.devices[i];
          updated.push({
            id: item.id,
            stableId: item.stableId,
            name: item.name,
            platform: item.platform,
            kind: item.kind,
            ip: item.ip,
            dnsName: item.dnsName,
            online: item.online,
            presence: item.presence,
            fromCache: item.fromCache,
            syncedAt: item.syncedAt,
            latencyMs: item.latencyMs,
            lastSeen: item.presence === DevicePresence.Online ? (nowLabel.length > 0 ? nowLabel : item.lastSeen) : item.lastSeen,
            keyExpiry: item.keyExpiry,
            isSelf: item.isSelf === true
          });
        }
        draft.devices = updated;
      }
    });
    void this.saveString(KEY_LANGUAGE, language);
  }

  // ---------- 节点身份备份 / 恢复 ----------

  async backupIdentity(expectedAccountKey: string): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return false;
    }
    const lock = await this.acquireIdentityLock();
    try {
      if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending) {
        return false;
      }
      if (expectedAccountKey.length > 0 && this.currentAccountKey() !== expectedAccountKey) {
        return false;
      }
      return await NativeCore.backupIdentityAsync(ctx.filesDir);
    } finally {
      lock();
    }
  }

  /**
   * 恢复节点身份：必须先确认本机未连接、后台任务已结束、扩展内核停稳；
   * 之后由 Rust 严格校验备份、原子替换并在失败时保留原身份。
   * 返回 ok / not_disconnected / busy / release_failed / failed。
   */
  async restoreIdentity(expectedAccountKey: string): Promise<string> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return 'failed';
    }
    if (this.state.connection !== ConnectionState.Disconnected) {
      return 'not_disconnected';
    }
    if (this.cleanupPending) {
      return 'failed';
    }
    if (this.identityUnavailable()) {
      return 'busy';
    }
    const lock = await this.acquireIdentityLock();
    let outcome = 'failed';
    let reconnect = false;
    let warmOnFail = false;
    try {
      if (this.state.connection !== ConnectionState.Disconnected) {
        outcome = 'not_disconnected';
        return outcome;
      }
      if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending) {
        outcome = 'failed';
        return outcome;
      }
      if (expectedAccountKey.length > 0 && this.currentAccountKey() !== expectedAccountKey) {
        outcome = 'busy';
        return outcome;
      }
      const wasSignedIn = this.state.loginStage === LoginStage.SignedIn;
      this.sessionEpoch++;
      this.pendingLoginConnect = false;
      this.desiredConnected = false;
      this.clearRetryTimer();
      this.retryAttempt = 0;
      this.intentSeq++;
      this.stopPolling();
      this.connectAckOpId = '';
      this.confirmDeadline = 0;
      this.verifying = false;
      this.accountConfirmSeq++;
      await this.credentialQueue;
      const bgStopped = await this.stopBackgroundConfirmed();
      const released = await this.releaseWarmCore();
      if (!bgStopped || !released) {
        outcome = 'release_failed';
        return outcome;
      }
      const ok = await NativeCore.restoreIdentityAsync(ctx.filesDir);
      if (!ok) {
        warmOnFail = wasSignedIn && !this.appInBackground;
        outcome = 'failed';
        return outcome;
      }
      await this.clearCachedAccountData();
      this.tunAddress = '';
      this.tunAddressOwner = '';
      this.tunAddressNode = '';
      this.openedAuthUrl = '';
      this.lastAuthoritativeSyncAt = 0;
      this.lastAppliedUpdatedAt = 0;
      this.accountVerified = false;
      this.verifiedAccountKey = '';
      this.clearCredentialUsage();
      this.apiBindingKey = '';
      this.warmStarted = false;
      this.connectionMayExist = false;
      this.uiCoreOwned = false;
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginStage = wasSignedIn ? LoginStage.SignedIn : LoginStage.SignedOut;
        draft.connection = ConnectionState.Disconnected;
        draft.connectionCached = false;
        draft.connectionStale = false;
        draft.connectionError = '';
        draft.account = null;
        draft.devices = [];
        draft.authUrl = '';
        draft.loginError = '';
        draft.apiConfigured = false;
        draft.apiIssue = '';
        draft.apiStored = this.apiStored;
      });
      if (wasSignedIn) {
        this.desiredConnected = true;
        this.retryAttempt = 0;
        reconnect = true;
      }
      outcome = 'ok';
      return outcome;
    } finally {
      lock();
      if (outcome === 'failed' && warmOnFail) {
        this.warmUpCore();
      } else if (outcome === 'ok' && reconnect) {
        if (this.state.loginStage === LoginStage.SignedIn && !this.cleanupPending &&
          this.state.connection === ConnectionState.Disconnected) {
          this.startConnection(true);
        }
      }
    }
  }

  // ---------- 设备管理 ----------

  private authoritativeFresh(device: MeshDevice): boolean {
    if (this.state.connection !== ConnectionState.Connected || this.identityUnavailable() ||
      !this.accountVerified || this.verifiedAccountKey !== this.currentAccountKey() ||
      !this.addressOwnershipValid() || device.stableId === this.tunAddressNode) {
      return false;
    }
    if (this.state.connectionStale) {
      return false;
    }
    const now = Date.now();
    if (this.lastAuthoritativeSyncAt <= 0 || now < this.lastAuthoritativeSyncAt || now - this.lastAuthoritativeSyncAt > DEVICE_SYNC_FRESH_MS) {
      return false;
    }
    // 最近一轮控制面确认若未同时取得对端列表，旧列表不算本次权威证据。
    if (this.lastAppliedUpdatedAt <= 0 || this.lastAuthoritativeSyncAt < this.lastAppliedUpdatedAt) {
      return false;
    }
    if (device.syncedAt !== this.lastAuthoritativeSyncAt) {
      return false;
    }
    return true;
  }

  /** 设备管理进度独立于设备在线状态；同一稳定 ID 的写操作互斥。 */
  deviceOperation(stableId: string): string {
    const lease = this.deviceOperations.get(stableId);
    return lease === undefined ? '' : lease.split(':')[0];
  }

  private beginDeviceOperation(stableId: string, kind: string): string {
    const lease = kind + ':' + (++this.deviceOperationSeq);
    this.deviceOperations.set(stableId, lease);
    this.mutate((_draft: MeshSnapshot): void => {});
    return lease;
  }

  private finishDeviceOperation(stableId: string, lease: string): void {
    if (this.deviceOperations.get(stableId) === lease) {
      this.deviceOperations.delete(stableId);
      this.mutate((_draft: MeshSnapshot): void => {});
    }
  }

  canRenameDevice(device: MeshDevice): boolean {
    const key = this.currentAccountKey();
    return this.state.loginStage === LoginStage.SignedIn && !this.cleanupPending &&
      this.state.apiConfigured && this.apiClientSecret.length > 0 && key.length > 0 &&
      this.apiBindingKey === key && this.accountVerified && this.verifiedAccountKey === key &&
      this.state.connection === ConnectionState.Connected && !this.state.connectionStale &&
      !this.identityUnavailable() && this.addressOwnershipValid() &&
      !device.fromCache && isSafeIdText(device.stableId, 128) &&
      (device.isSelf === true ? device.stableId === this.tunAddressNode : this.authoritativeFresh(device));
  }

  /** 使用真实稳定 ID 修改服务器上的机器名。账号或凭据变化后禁止继续写入。 */
  async renameDevice(deviceId: string, name: string): Promise<string> {
    const value = name.trim().toLowerCase();
    if (!isValidMachineName(value)) {
      return 'invalid_name';
    }
    const target = this.findDevice(deviceId);
    if (target === null || !this.canRenameDevice(target)) {
      return 'stale';
    }
    const stableId = target.stableId;
    if (this.deviceOperation(stableId).length > 0) {
      return 'busy';
    }
    const accountKey = this.currentAccountKey();
    const guard = this.deleteGuardToken();
    const current = (): boolean => {
      const device = this.findDevice(deviceId);
      return this.stillSameSession(accountKey, guard) && device !== null &&
        device.stableId === stableId && this.canRenameDevice(device);
    };
    const lease = this.beginDeviceOperation(stableId, 'rename');
    try {
      const token = await TailscaleApi.requestAccessToken(this.apiClientId, this.apiClientSecret);
      if (token.error.length > 0) {
        return token.error;
      }
      if (!current()) {
        return 'stale';
      }
      const preflight = await TailscaleApi.queryDevice(token.token, stableId);
      if (!current()) {
        return 'stale';
      }
      if (preflight.code !== 'exists') {
        return preflight.code;
      }
      if (preflight.id !== stableId) {
        return 'stale';
      }
      const outcome = await TailscaleApi.renameDeviceOnce(token.token, stableId, value);
      if (!this.stillSameSession(accountKey, guard)) {
        return 'stale';
      }
      if (outcome.code !== 'ok' && outcome.code !== 'timeout' && outcome.code !== 'network') {
        return outcome.code;
      }
      // 写入超时不盲重试；读取服务端名称确认是否实际生效。
      const verified = await TailscaleApi.queryDevice(token.token, stableId);
      if (!this.stillSameSession(accountKey, guard)) {
        return 'stale';
      }
      const dns = verified.name ?? '';
      if (verified.code === 'exists' && verified.id === stableId &&
        dns.split('.')[0] === value) {
        this.mutate((draft: MeshSnapshot): void => {
          for (let i = 0; i < draft.devices.length; i++) {
            if (draft.devices[i].stableId === stableId) {
              draft.devices[i].name = value;
              if (dns.indexOf('.') >= 0) {
                draft.devices[i].dnsName = dns;
              }
            }
          }
        });
        return 'ok';
      }
      return outcome.code === 'ok' ? 'sync_pending' : 'unknown_result';
    } finally {
      this.finishDeviceOperation(stableId, lease);
    }
  }

  /** 仅当设备来自最新权威状态、明确离线、非本机且拥有可校验稳定 ID 时允许删除。 */
  canDeleteDevice(device: MeshDevice): boolean {
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending) {
      return false;
    }
    if (device.isSelf === true) {
      return false;
    }
    if (device.presence !== DevicePresence.Offline) {
      return false;
    }
    if (device.fromCache) {
      return false;
    }
    if (device.stableId.length === 0 || !isSafeIdText(device.stableId, 128)) {
      return false;
    }
    return this.authoritativeFresh(device);
  }

  private findDevice(deviceId: string): MeshDevice | null {
    const devices = this.state.devices;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].id === deviceId) {
        return devices[i];
      }
    }
    return null;
  }

  /** 删除确认前后核对的非敏感上下文令牌：会话/账号确认/凭据代号/归属/清理状态。 */
  deleteGuardToken(): string {
    return this.sessionEpoch + '|' + this.accountConfirmSeq + '|' + this.credentialRevision + '|' +
      this.currentAccountKey() + '|' + this.apiBindingKey + '|' + this.activeOpId + '|' +
      this.tunAddressNode + '|' + (this.cleanupPending ? '1' : '0');
  }

  private stillSameSession(accountKey: string, guard: string): boolean {
    return this.state.loginStage === LoginStage.SignedIn && !this.cleanupPending &&
      !this.identityUnavailable() && this.accountVerified && this.verifiedAccountKey === accountKey &&
      this.deleteGuardToken() === guard && this.currentAccountKey() === accountKey;
  }

  private stillAuthorizedForDelete(deviceId: string, stableId: string, accountKey: string, guard: string): boolean {
    if (!this.stillSameSession(accountKey, guard)) {
      return false;
    }
    if (!this.state.apiConfigured || this.apiClientSecret.length === 0) {
      return false;
    }
    if (this.apiBindingKey !== accountKey) {
      return false;
    }
    const device = this.findDevice(deviceId);
    if (device === null || device.stableId !== stableId || device.isSelf === true) {
      return false;
    }
    if (device.presence !== DevicePresence.Offline || device.fromCache) {
      return false;
    }
    return this.authoritativeFresh(device);
  }

  // refresh 的 OK 仅表示请求已受理。等到控制面和对端列表在本次预检后一起更新，才允许提交。
  private async recheckOffline(deviceId: string, stableId: string, key: string, guard: string): Promise<string> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return 'unknown';
    }
    const current = (): boolean => this.stillAuthorizedForDelete(deviceId, stableId, key, guard);
    const rpc = CoreRpc.getInstance();
    const op = this.activeOpId;
    const since = Math.max(Date.now(), this.lastAuthoritativeSyncAt);
    try {
      if (!rpc.isConnected()) {
        await rpc.connect(ctx.filesDir);
      }
      if (!current() || await rpc.request('refresh', 2000, {
        opId: systemOperationId(), isCurrent: current
      }) !== 'OK') {
        return 'unknown';
      }
    } catch (error) {
      return 'unknown';
    }
    for (let i = 0; i < 25 && current(); i++) {
      const status = NativeCore.readStatusFile(ctx.filesDir);
      const now = Date.now();
      if (!this.isStatusReadyForConfirm(status, op, now) || !status.profileVerified ||
        this.credentialKeyFor(status.loginName, status.tailnet) !== key || status.selfNode === null ||
        status.selfNode.id !== this.tunAddressNode || status.ipv4 !== this.tunAddress ||
        status.selfNode.ipv4 !== this.tunAddress || status.selfNode.id === stableId) {
        return 'stale';
      }
      if (status.peersSyncedAtMs > since && status.peersSyncedAtMs === status.updatedAtMs &&
        status.updatedAtMs <= now && status.updatedAtMs >= this.lastAppliedUpdatedAt) {
        const matches = status.peers.filter((peer: CoreNode): boolean => peer.id === stableId);
        if (matches.length !== 1 || matches[0].status !== 'offline') {
          return matches.length === 1 && matches[0].status === 'online' ? 'online' : 'unknown';
        }
        this.applyAuthorizedUpdate(op, status);
        return current() ? 'offline' : 'stale';
      }
      await this.wait(200);
    }
    // 常规轮询可能先于这一轮检查应用了新快照。
    const latest = this.findDevice(deviceId);
    if (this.stillSameSession(key, guard) && latest !== null && latest.stableId === stableId &&
      latest.syncedAt > since && latest.presence === DevicePresence.Online) {
      return 'online';
    }
    return 'unknown';
  }

  /**
   * 删除设备：确认后与取令牌后都复核会话、账户/网络归属、凭据代号、目标与本机权威离线状态；
   * 任一复核失败或新鲜状态不可得都不发送 DELETE。超时先查询结果，不盲目重复 DELETE。
   */
  async deleteDevice(deviceId: string): Promise<string> {
    if (this.state.loginStage !== LoginStage.SignedIn || this.cleanupPending) {
      return 'session';
    }
    if (!this.state.apiConfigured || this.apiClientSecret.length === 0) {
      if (this.apiStored && this.state.apiIssue === 'binding_required') {
        return 'binding_required';
      }
      return 'no_credentials';
    }
    const target = this.findDevice(deviceId);
    if (target === null) {
      return 'stale';
    }
    if (target.isSelf === true) {
      return 'self';
    }
    if (target.presence === DevicePresence.Online) {
      return 'online';
    }
    if (target.presence === DevicePresence.Unknown) {
      return 'unknown';
    }
    if (target.fromCache) {
      return 'cached';
    }
    if (!this.canDeleteDevice(target)) {
      return 'stale';
    }
    if (target.stableId.length === 0 || !isSafeIdText(target.stableId, 128)) {
      return 'stale';
    }
    if (this.deviceOperation(target.stableId).length > 0) {
      return 'busy';
    }
    const accountKey = this.currentAccountKey();
    if (accountKey.length === 0 || this.apiBindingKey !== accountKey) {
      return 'binding_required';
    }
    const lease = this.beginDeviceOperation(target.stableId, 'delete');
    try {
      const capturedId = this.apiClientId;
      const capturedSecret = this.apiClientSecret;
      const guard = this.deleteGuardToken();
      const stableId = target.stableId;
      const tokenOutcome: TokenOutcome = await TailscaleApi.requestAccessToken(capturedId, capturedSecret);
      if (tokenOutcome.error.length > 0) {
        if (tokenOutcome.error === 'timeout') {
          return 'network';
        }
        return tokenOutcome.error;
      }
      if (!this.stillAuthorizedForDelete(deviceId, stableId, accountKey, guard)) {
        return 'stale';
      }
      // 提交前必须取得该目标的权威当前状态：仅明确离线、非本机且标识一致才允许 DELETE。
      const preflight: QueryOutcome = await TailscaleApi.queryDevice(tokenOutcome.token, stableId);
      if (!this.stillAuthorizedForDelete(deviceId, stableId, accountKey, guard)) {
        return 'stale';
      }
      if (preflight.code === 'not_found') {
        await this.finalizeDelete(deviceId, stableId, accountKey, guard);
        return 'ok';
      }
      if (preflight.code !== 'exists') {
        return preflight.code === 'timeout' ? 'network' : preflight.code;
      }
      if (preflight.isSelf) {
        return 'self';
      }
      if (preflight.id !== stableId) {
        return 'stale';
      }
      if (preflight.status === 'online') {
        return 'online';
      }
      if (preflight.status !== 'recheck') {
        return 'unknown';
      }
      const checked = await this.recheckOffline(deviceId, stableId, accountKey, guard);
      if (checked !== 'offline') {
        return checked;
      }
      if (!this.stillAuthorizedForDelete(deviceId, stableId, accountKey, guard)) {
        return 'stale';
      }
      const outcome: DeleteOutcome = await TailscaleApi.deleteDeviceOnce(tokenOutcome.token, stableId);
      let result = outcome.code;
      if (result === 'timeout') {
        if (!this.stillSameSession(accountKey, guard)) {
          return 'unknown_result';
        }
        const query: QueryOutcome = await TailscaleApi.queryDevice(tokenOutcome.token, stableId);
        if (query.code === 'not_found') {
          result = 'ok';
        } else if (query.code === 'exists') {
          result = 'still_exists';
        } else if (query.code === 'unauthorized' || query.code === 'forbidden') {
          result = query.code;
        } else {
          result = 'unknown_result';
        }
      } else if (result === 'not_found') {
        result = 'ok';
      }
      if (result === 'ok') {
        await this.finalizeDelete(deviceId, stableId, accountKey, guard);
        return 'ok';
      }
      return result;
    } finally {
      this.finishDeviceOperation(target.stableId, lease);
    }
  }

  private async finalizeDelete(deviceId: string, stableId: string, accountKey: string, guard: string): Promise<void> {
    if (this.stillSameSession(accountKey, guard)) {
      this.removeDeviceByIds(deviceId, stableId);
      const account = this.state.account;
      if (account !== null) {
        await this.saveDeviceCache(account.loginName, account.tailnet, this.state.devices);
      }
    }
  }

  private removeDeviceByIds(deviceId: string, stableId: string): void {
    this.mutate((draft: MeshSnapshot): void => {
      const kept: MeshDevice[] = [];
      for (let i = 0; i < draft.devices.length; i++) {
        const item = draft.devices[i];
        if (item.id !== deviceId && !(item.stableId.length > 0 && item.stableId === stableId)) {
          kept.push(item);
        }
      }
      draft.devices = kept;
    });
  }

  // ---------- 设备列表映射与缓存 ----------

  private deviceSignature(devices: MeshDevice[]): string {
    let signature = '';
    for (let i = 0; i < devices.length; i++) {
      const item = devices[i];
      signature += item.id + '|' + item.stableId + '|' + item.name + '|' + item.ip + '|' +
        item.presence + '|' + (item.fromCache ? '1' : '0') + '|' + (item.isSelf === true ? '1' : '0') + '|' +
        item.latencyMs + '|' + item.dnsName + '|' + item.lastSeen + '|' + item.keyExpiry + ';';
    }
    return signature;
  }

  /** 设备列表的权威同步版本：仅接受对端列表成功同步时间。 */
  private statusSyncStamp(status: CoreStatus): number {
    if (typeof status.peersSyncedAtMs === 'number' && status.peersSyncedAtMs > 0) {
      return status.peersSyncedAtMs;
    }
    return 0;
  }

  private mapCoreDevices(status: CoreStatus, confirmedSession: string = ''): MeshDevice[] {
    const nowLabel = this.resourceLabel($r('app.string.device_seen_now'));
    const syncStamp = this.statusSyncStamp(status);
    const stamp = syncStamp;
    const devices: MeshDevice[] = [];
    const self = status.selfNode;
    if (self !== null) {
      const selfIp = self.ipv4.length > 0 ? self.ipv4 : self.ipv6;
      if (selfIp.length > 0) {
        // 真实挂载已确认后，本机状态跟随连接卡。控制面可能不下发本机 Online 字段。
        // 登录、地址刷新及缓存都不代表本机 TUN 已连接，对端继续使用独立三态。
        const selfPresence = confirmedSession.length > 0 && status.attached && !status.cached &&
          status.phase === 'authorized' && status.session === confirmedSession
          ? DevicePresence.Online : DevicePresence.Offline;
        const legacyName = self.hostname.length === 0 || self.hostname === LEGACY_HOSTNAME;
        const selfStable = isSafeIdText(self.id, 128) ? self.id : '';
        devices.push({
          id: self.id.length > 0 ? self.id : 'self:' + selfIp,
          stableId: selfStable,
          name: self.dnsName.length > 0 ? self.dnsName.split('.')[0] :
            (legacyName ? this.resolveHostname() : self.hostname),
          platform: '',
          kind: DeviceKind.Computer,
          ip: selfIp,
          dnsName: self.dnsName.length > 0 ? self.dnsName : '—',
          online: selfPresence === DevicePresence.Online,
          presence: selfPresence,
          fromCache: false,
          syncedAt: stamp,
          latencyMs: self.latencyMs >= 0 ? self.latencyMs : -1,
          lastSeen: selfPresence === DevicePresence.Online ? (nowLabel.length > 0 ? nowLabel : '—') :
            (self.lastSeen.length > 0 ? self.lastSeen : '—'),
          keyExpiry: self.keyExpiry.length > 0 ? self.keyExpiry : '—',
          isSelf: true
        });
      }
    }
    const peers = status.peers;
    for (let i = 0; i < peers.length; i++) {
      const node = peers[i];
      const ip = node.ipv4.length > 0 ? node.ipv4 : node.ipv6;
      if (ip.length === 0) {
        continue;
      }
      const fallbackName = node.dnsName.length > 0 ? node.dnsName : ip;
      const presence = presenceFromCoreStatus(node.status);
      const stable = isSafeIdText(node.id, 128) ? node.id : '';
      devices.push({
        id: node.id.length > 0 ? node.id : fallbackName,
        stableId: stable,
        name: node.dnsName.length > 0 ? node.dnsName.split('.')[0] :
          (node.hostname.length > 0 ? node.hostname : fallbackName),
        platform: '',
        kind: DeviceKind.Computer,
        ip: ip,
        dnsName: node.dnsName.length > 0 ? node.dnsName : '—',
        online: presence === DevicePresence.Online,
        presence: presence,
        fromCache: false,
        syncedAt: stamp,
        latencyMs: node.latencyMs >= 0 ? node.latencyMs : -1,
        lastSeen: presence === DevicePresence.Online ? (nowLabel.length > 0 ? nowLabel : '—') :
          (node.lastSeen.length > 0 ? node.lastSeen : '—'),
        keyExpiry: node.keyExpiry.length > 0 ? node.keyExpiry : '—',
        isSelf: false
      });
    }
    devices.sort((a: MeshDevice, b: MeshDevice): number => {
      if ((a.isSelf === true) !== (b.isSelf === true)) {
        return a.isSelf === true ? -1 : 1;
      }
      const rankA = a.presence === DevicePresence.Online ? 0 : (a.presence === DevicePresence.Unknown ? 1 : 2);
      const rankB = b.presence === DevicePresence.Online ? 0 : (b.presence === DevicePresence.Unknown ? 1 : 2);
      if (rankA !== rankB) {
        return rankA - rankB;
      }
      return a.name.localeCompare(b.name);
    });
    return devices;
  }

  private parseCachedDevices(raw: string, cacheAt: number): MeshDevice[] {
    try {
      const parsed = JSON.parse(raw) as MeshDevice[];
      if (!Array.isArray(parsed)) {
        return [];
      }
      const out: MeshDevice[] = [];
      for (let i = 0; i < parsed.length; i++) {
        const d = parsed[i];
        if (d === null || d === undefined || d.id === undefined || d.name === undefined || d.ip === undefined) {
          continue;
        }
        let presence = DevicePresence.Unknown;
        if (d.presence === DevicePresence.Online || d.presence === DevicePresence.Offline ||
          d.presence === DevicePresence.Unknown) {
          presence = d.presence;
        } else if (d.online === true) {
          presence = DevicePresence.Online;
        }
        const stable = typeof d.stableId === 'string' && isSafeIdText(d.stableId, 128) ? d.stableId : '';
        out.push({
          id: String(d.id),
          stableId: stable,
          name: String(d.name),
          platform: d.platform !== undefined ? String(d.platform) : '',
          kind: d.kind !== undefined ? d.kind : DeviceKind.Computer,
          ip: String(d.ip),
          dnsName: d.dnsName !== undefined ? String(d.dnsName) : '—',
          online: presence === DevicePresence.Online,
          presence: presence,
          fromCache: true,
          syncedAt: cacheAt > 0 ? cacheAt : (typeof d.syncedAt === 'number' ? d.syncedAt : 0),
          latencyMs: typeof d.latencyMs === 'number' ? d.latencyMs : -1,
          lastSeen: d.lastSeen !== undefined ? String(d.lastSeen) : '—',
          keyExpiry: d.keyExpiry !== undefined ? String(d.keyExpiry) : '—',
          isSelf: d.isSelf === true
        });
      }
      return out;
    } catch (error) {
      return [];
    }
  }

  private async saveDeviceCache(loginName: string, tailnet: string, devices: MeshDevice[]): Promise<void> {
    if (this.prefs === undefined || devices.length === 0 || loginName.length === 0) {
      return;
    }
    try {
      await this.prefs.put(KEY_DEVICE_CACHE_OWNER, loginName + '|' + tailnet);
      await this.prefs.put(KEY_DEVICE_CACHE, JSON.stringify(devices));
      await this.prefs.put(KEY_DEVICE_CACHE_AT, Date.now());
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] save device cache failed');
    }
  }

  private markSelfOfflineIn(draft: MeshSnapshot): void {
    const updated: MeshDevice[] = [];
    for (let i = 0; i < draft.devices.length; i++) {
      const d = draft.devices[i];
      if (d.isSelf === true) {
        updated.push({
          id: d.id,
          stableId: d.stableId,
          name: d.name,
          platform: d.platform,
          kind: d.kind,
          ip: d.ip,
          dnsName: d.dnsName,
          online: false,
          presence: DevicePresence.Offline,
          fromCache: d.fromCache,
          syncedAt: d.syncedAt,
          latencyMs: -1,
          lastSeen: '—',
          keyExpiry: d.keyExpiry,
          isSelf: true
        });
      } else {
        updated.push(d);
      }
    }
    draft.devices = updated;
  }

  // ---------- 持久化 ----------

  private async saveBool(key: string, value: boolean): Promise<void> {
    if (this.prefs === undefined) {
      return;
    }
    try {
      await this.prefs.put(key, value);
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] save preference failed');
    }
  }

  private async saveString(key: string, value: string): Promise<void> {
    await this.writeStringChecked(key, value);
  }

  private saveSession(account: MeshAccount): Promise<void> {
    const epoch = this.sessionEpoch;
    this.sessionQueue = this.sessionQueue.then(async (): Promise<void> => {
      if (epoch === this.sessionEpoch && !this.cleanupPending) {
        await this.writeSession(account);
      }
    });
    return this.sessionQueue;
  }

  private async writeSession(account: MeshAccount): Promise<void> {
    if (this.prefs === undefined) {
      return;
    }
    try {
      await this.prefs.put(KEY_SIGNED_IN, false);
      await this.prefs.flush();
      await this.prefs.put(KEY_LOGIN_NAME, account.loginName);
      await this.prefs.put(KEY_DISPLAY_NAME, account.displayName);
      await this.prefs.put(KEY_AVATAR_URL, account.avatarUrl);
      await this.prefs.put(KEY_TAILNET, account.tailnet);
      await this.prefs.put(KEY_METHOD, account.loginMethod);
      await this.prefs.put(KEY_SESSION_REAL, true);
      await this.prefs.put(KEY_SIGNED_IN, true);
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] save session failed');
    }
  }

  private async clearSession(): Promise<boolean> {
    await this.sessionQueue;
    await this.addressQueue;
    if (this.prefs === undefined) {
      return false;
    }
    try {
      await this.prefs.put(KEY_SIGNED_IN, false);
      await this.prefs.put(KEY_LOGIN_NAME, '');
      await this.prefs.put(KEY_DISPLAY_NAME, '');
      await this.prefs.put(KEY_AVATAR_URL, '');
      await this.prefs.put(KEY_TAILNET, '');
      await this.prefs.put(KEY_METHOD, 'browser');
      await this.prefs.put(KEY_SESSION_REAL, false);
      await this.prefs.put(KEY_DEVICE_CACHE, '');
      await this.prefs.put(KEY_DEVICE_CACHE_OWNER, '');
      await this.prefs.put(KEY_DEVICE_CACHE_AT, 0);
      await this.prefs.put(KEY_TUN_ADDRESS, '');
      await this.prefs.put(KEY_TUN_ADDRESS_OWNER, '');
      await this.prefs.put(KEY_TUN_ADDRESS_NODE, '');
      await this.prefs.put(KEY_LAST_ERROR, '');
      await this.prefs.flush();
      const persisted = await this.prefs.get(KEY_SIGNED_IN, true);
      return persisted === false || persisted === 'false' || persisted === 0;
    } catch (error) {
      console.warn('[YMesh] clear session failed');
      return false;
    }
  }

  private async clearCachedAccountData(): Promise<void> {
    await this.sessionQueue;
    await this.addressQueue;
    if (this.prefs === undefined) {
      return;
    }
    try {
      await this.prefs.put(KEY_LOGIN_NAME, '');
      await this.prefs.put(KEY_DISPLAY_NAME, '');
      await this.prefs.put(KEY_AVATAR_URL, '');
      await this.prefs.put(KEY_TAILNET, '');
      await this.prefs.put(KEY_DEVICE_CACHE, '');
      await this.prefs.put(KEY_DEVICE_CACHE_OWNER, '');
      await this.prefs.put(KEY_DEVICE_CACHE_AT, 0);
      await this.prefs.put(KEY_TUN_ADDRESS, '');
      await this.prefs.put(KEY_TUN_ADDRESS_OWNER, '');
      await this.prefs.put(KEY_TUN_ADDRESS_NODE, '');
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] clear account cache failed');
    }
  }
}
