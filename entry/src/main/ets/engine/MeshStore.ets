import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { deviceInfo } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { window } from '@kit.ArkUI';
import { loadApiSecret, removeApiSecret, saveApiSecret } from '../common/SecureStore';
import {
  ConnectionState,
  copySnapshot,
  DeviceKind,
  initialSnapshot,
  LoginStage,
  MeshAccount,
  MeshDevice,
  MeshSnapshot,
  SignInOutcome
} from './MeshTypes';
import { CoreStatus, NativeCore } from './NativeCore';
import { TailscaleApi } from './TailscaleApi';
import { backgroundKeeper } from '../common/BackgroundKeeper';
import { VpnController } from '../common/VpnController';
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
const KEY_TUN_ADDRESS: string = 'tun_address';
const KEY_TUN_HOSTNAME: string = 'tun_hostname';
const KEY_DEVICE_CACHE: string = 'device_cache';
const KEY_DEVICE_CACHE_OWNER: string = 'device_cache_owner';
const KEY_DEVICE_CACHE_AT: string = 'device_cache_at';
const DEFAULT_HOSTNAME: string = 'ymesh';
const LEGACY_HOSTNAME: string = 'ymesh';
const POLL_INTERVAL_MS: number = 250;
const AUTH_KEY_TIMEOUT_MS: number = 30000;
const CONNECT_RPC_TIMEOUT_MS: number = 20000;
const RELEASE_RPC_TIMEOUT_MS: number = 15000;
const DEVICE_CACHE_TTL_MS: number = 7 * 24 * 60 * 60 * 1000;
const RETRY_BASE_MS: number = 2500;
const RETRY_MAX_MS: number = 30000;
const RETRY_MAX_ATTEMPTS: number = 8;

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

function isHttpsUrl(url: string): boolean {
  return url.startsWith('https://') && url.indexOf('\n') < 0 && url.indexOf('\r') < 0;
}

/**
 * YMesh 状态中心：登录、连接、设备列表与偏好统一从这里读取。
 * 真实内核由 rust-core（tailscale-rs）经 NAPI 提供，界面只依赖 MeshSnapshot；
 * 内核状态通过 250ms 轮询同步到快照，不包含任何本地演示/假连接逻辑。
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
  private openedAuthUrl: string = '';
  private apiClientId: string = '';
  private apiClientSecret: string = '';
  private appInBackground: boolean = false;
  private cachedHostname: string = '';
  private tunAddress: string = '';
  private tunHostname: string = '';
  private vpnActive: boolean = false;
  /** 全预热中的 VPN 扩展（内核已就绪，空闲时本机离线，按需挂载 TUN）。 */
  private warmStarted: boolean = false;
  private desiredConnected: boolean = false;
  private retryTimer: number = -1;
  private retryAttempt: number = 0;
  private networkTimer: number = -1;
  private netConn: connection.NetConnection | undefined = undefined;
  private lastPhase: string = '';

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
    this.registerNetworkListener();
    if (this.initPromise === undefined) {
      this.initPromise = this.load(context);
    }
    return this.initPromise;
  }

  /** 宿主上下文不可用时也让首屏尽快结束，避免停在开屏。 */
  markInitialized(): void {
    if (!this.state.initialized) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.initialized = true;
      });
    }
  }

  private async load(context: common.UIAbilityContext): Promise<void> {
    try {
      this.prefs = await preferences.getPreferences(context, { name: STORE_NAME });
      const autoReconnect = Boolean(await this.prefs.get(KEY_AUTO_RECONNECT, true));
      const keepAlive = Boolean(await this.prefs.get(KEY_KEEP_ALIVE, true));
      const signedIn = Boolean(await this.prefs.get(KEY_SIGNED_IN, false));
      const realSession = Boolean(await this.prefs.get(KEY_SESSION_REAL, false));
      const loginName = String(await this.prefs.get(KEY_LOGIN_NAME, ''));
      const displayName = String(await this.prefs.get(KEY_DISPLAY_NAME, ''));
      const avatarUrl = String(await this.prefs.get(KEY_AVATAR_URL, ''));
      const tailnet = String(await this.prefs.get(KEY_TAILNET, ''));
      const cacheOwner = String(await this.prefs.get(KEY_DEVICE_CACHE_OWNER, ''));
      const cacheRaw = String(await this.prefs.get(KEY_DEVICE_CACHE, ''));
      const cacheAt = Number(await this.prefs.get(KEY_DEVICE_CACHE_AT, 0));
      const cacheFresh = cacheAt > 0 && Date.now() - cacheAt <= DEVICE_CACHE_TTL_MS;
      let cachedDevices: MeshDevice[] = [];
      if (signedIn && realSession && loginName.length > 0 && cacheFresh &&
        cacheOwner === loginName + '|' + tailnet && cacheRaw.length > 0) {
        cachedDevices = this.parseCachedDevices(cacheRaw);
      }
      this.apiClientId = String(await this.prefs.get(KEY_API_CLIENT_ID, ''));
      const legacySecret = String(await this.prefs.get(KEY_API_CLIENT_SECRET, ''));
      let secureSecret = await loadApiSecret();
      if (secureSecret.length === 0 && legacySecret.length > 0) {
        if (await saveApiSecret(legacySecret)) {
          secureSecret = legacySecret;
          await this.saveString(KEY_API_CLIENT_SECRET, '');
        } else {
          // 资产库不可用时保留 preferences 中的旧明文，避免凭据丢失；下次保存成功会清空明文。
          secureSecret = legacySecret;
        }
      }
      this.apiClientSecret = secureSecret;
      this.tunAddress = String(await this.prefs.get(KEY_TUN_ADDRESS, ''));
      this.tunHostname = String(await this.prefs.get(KEY_TUN_HOSTNAME, ''));
      const method = String(await this.prefs.get(KEY_METHOD, 'browser'));
      const appearance = normalizeAppearance(String(await this.prefs.get(KEY_APPEARANCE, APPEARANCE_SYSTEM)));
      const language = normalizeLanguage(String(await this.prefs.get(KEY_LANGUAGE, LANGUAGE_SYSTEM)));
      const appContext = context.getApplicationContext();
      applyColorMode(appContext, appearance);
      applyLanguage(appContext, language);
      applySystemBarsForContext(context, appearance);
      // 旧「预览引擎」的演示会话没有真实节点密钥，迁移时清理掉并回到登录页。
      if (signedIn && !realSession) {
        await this.clearSession();
      }
      const hasSession = signedIn && realSession && loginName.length > 0;
      this.mutate((draft: MeshSnapshot): void => {
        draft.autoReconnect = autoReconnect;
        draft.backgroundKeepAlive = keepAlive;
        draft.appearance = appearance;
        draft.language = language;
        draft.initialized = true;
        draft.connection = ConnectionState.Disconnected;
        draft.apiConfigured = this.apiClientId.length > 0 && this.apiClientSecret.length > 0;
        if (hasSession) {
          draft.loginStage = LoginStage.SignedIn;
          draft.account = {
            loginName: loginName,
            displayName: displayName,
            avatarUrl: avatarUrl,
            tailnet: tailnet,
            loginMethod: method
          };
          // 冷启动先用缓存的设备列表占位，避免首屏空白；真实在线状态会在控制面确认后覆盖更新。
          draft.devices = cachedDevices;
          if (cachedDevices.length > 0) {
            this.markSelfOfflineIn(draft);
          }
        }
      });
      if (hasSession) {
        if (this.tunHostname.length === 0) {
          this.tunHostname = this.resolveHostname();
          void this.saveString(KEY_TUN_HOSTNAME, this.tunHostname);
        }
        if (autoReconnect) {
          this.desiredConnected = true;
          this.startConnection();
        } else if (!this.appInBackground) {
          this.warmUpCore();
        }
      }
    } catch (error) {
      console.warn('[YMesh] load preferences failed: ' + (error as Error).message);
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
      target[i](copySnapshot(next));
    }
  }

  // ---------- 真实内核轮询 ----------

  private wait(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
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

  /** 用设备市场名生成 tailnet 主机名（如 HUAWEI Pura X View → pura-x-view），避免所有设备都叫 ymesh。 */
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
    this.cachedHostname = out.length > 0 ? out : DEFAULT_HOSTNAME;
    console.info('[YMesh] resolved hostname raw=' + raw + ' out=' + this.cachedHostname);
    return this.cachedHostname;
  }

  private launchCore(authKey: string): number {
    this.stopPolling();
    const runId = ++this.coreGeneration;
    if (this.abilityContext !== undefined) {
      try {
        console.info('[YMesh] launch core dir=' + this.abilityContext.filesDir + ' authKey=' + (authKey.length > 0 ? 'yes' : 'no'));
        NativeCore.loginStart(this.abilityContext.filesDir, authKey, this.resolveHostname());
      } catch (error) {
        console.warn('[YMesh] native loginStart failed: ' + (error as Error).message);
      }
    }
    return runId;
  }

  private startPolling(runId: number, mode: string): void {
    this.stopPolling();
    this.lastPhase = '';
    this.pollRunId = runId;
    this.pollMode = mode;
    this.pollTimer = setInterval(() => {
      this.pollTick();
    }, POLL_INTERVAL_MS);
  }

  /** 应用进入后台：满足条件时申请系统 dataTransfer 长时任务，真正保活进程与内核连接。 */
  onAppBackground(): void {
    this.appInBackground = true;
    // 已连接或正在连接时，只要开启后台保活就申请长时任务，让连接过程与在线状态在后台继续。
    if (this.state.loginStage === LoginStage.SignedIn &&
      (this.state.connection === ConnectionState.Connected ||
        this.state.connection === ConnectionState.Connecting) &&
      this.state.backgroundKeepAlive &&
      this.abilityContext !== undefined) {
      if (!backgroundKeeper.isActive()) {
        void backgroundKeeper.start(this.abilityContext);
      }
    }
    // 仅预热、并未真正连接时，退到后台就释放预热扩展与内核。
    if (this.state.loginStage === LoginStage.SignedIn &&
      this.state.connection === ConnectionState.Disconnected && this.warmStarted) {
      void this.releaseWarmCore();
    }
  }

  private currentConnectionState(): ConnectionState {
    return this.state.connection;
  }

  /** 回到前台：长时任务保持运行；已连接时立即重新获取一次真实状态，未连接时校验预热扩展并重新预热。 */
  onAppForeground(): void {
    this.appInBackground = false;
    if (this.state.connection === ConnectionState.Disconnected) {
      this.retryAttempt = 0;
    }
    this.tryReconnectIfNeeded();
    if (this.state.loginStage !== LoginStage.SignedIn) {
      return;
    }
    if (this.state.connection === ConnectionState.Connected) {
      void this.refreshOnForeground();
      return;
    }
    if (this.state.connection === ConnectionState.Connecting && this.vpnActive) {
      if (this.pollTimer < 0) {
        this.startPolling(this.coreGeneration, 'vpn');
      } else {
        this.pollTick();
      }
      if (this.currentConnectionState() === ConnectionState.Connected) {
        void this.refreshOnForeground();
      }
      return;
    }
    if (this.state.connection === ConnectionState.Disconnected) {
      void this.ensureWarmAlive();
    }
  }

  /** 已连接状态下回到前台：请求扩展内核立即刷新状态/延迟；扩展不可用时按掉线重连恢复。 */
  private async refreshOnForeground(): Promise<void> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    if (this.pollTimer < 0 && this.vpnActive) {
      this.startPolling(this.coreGeneration, 'vpn');
    }
    const rpc = CoreRpc.getInstance();
    try {
      if (!rpc.isConnected()) {
        await rpc.connect(ctx.filesDir);
      }
      const reply = await rpc.request('refresh', 3000);
      if (reply !== 'OK') {
        throw new Error('refresh failed');
      }
      this.warmStarted = true;
      console.info('[YMesh] foreground refresh requested');
    } catch (error) {
      await rpc.close();
      console.warn('[YMesh] foreground refresh failed, resetting connection');
      this.warmStarted = false;
      this.vpnActive = false;
      this.coreGeneration++;
      this.stopPolling();
      this.stopBackgroundTask();
      this.mutate((draft: MeshSnapshot): void => {
        draft.connection = ConnectionState.Disconnected;
        draft.connectionCached = false;
        this.markSelfOfflineIn(draft);
      });
      this.retryAttempt = 0;
      if (this.desiredConnected && this.state.autoReconnect) {
        this.startConnection();
      } else {
        this.warmUpCore();
      }
    }
  }

  /** 校验预热扩展仍存活（可能被系统回收）；否则复位标志并重新拉起。 */
  private async ensureWarmAlive(): Promise<void> {
    if (this.state.loginStage !== LoginStage.SignedIn ||
      this.state.connection !== ConnectionState.Disconnected ||
      this.appInBackground || this.abilityContext === undefined) {
      return;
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
      if (!this.appInBackground && this.state.connection === ConnectionState.Disconnected) {
        this.warmUpCore();
      }
    }
  }

  /** 全预热：提前拉起 VPN 扩展进程并预热内核（空闲保持离线，挂载 TUN 后再上线，重连直接挂回）。 */
  private warmUpCore(): void {
    if (this.state.loginStage !== LoginStage.SignedIn || this.tunAddress.length === 0) {
      return;
    }
    if (this.abilityContext === undefined || this.warmStarted) {
      return;
    }
    this.warmStarted = true;
    const ctx = this.abilityContext;
    void VpnController.start(ctx).then((ok: boolean) => {
      if (!ok) {
        this.warmStarted = false;
      }
    });
  }

  /**
   * 释放预热扩展与内核：先让扩展执行 release（停稳内核并等待关闭完成），再停止扩展进程，
   * 保证之后删密钥/写身份文件时不会被旧内核回写。
   */
  private async releaseWarmCore(): Promise<void> {
    this.warmStarted = false;
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    const rpc = CoreRpc.getInstance();
    let released = false;
    try {
      if (!rpc.isConnected()) {
        await rpc.connect(ctx.filesDir);
      }
      const reply = await rpc.request('release', RELEASE_RPC_TIMEOUT_MS);
      released = reply === 'OK';
    } catch (error) {
      released = false;
    }
    await rpc.close();
    try {
      await VpnController.stop(ctx);
    } catch (error) {
      // 忽略停止失败。
    }
    if (!released) {
      // 无法确认扩展停稳时多留一点时间让 onDestroy 完成，降低密钥文件竞态窗口。
      await this.wait(500);
    }
  }

  /** 连接建立后立即申请长时任务，保证节点在后台也保持在线。 */
  private ensureBackgroundTask(): void {
    if (this.state.backgroundKeepAlive && this.state.connection === ConnectionState.Connected &&
      this.abilityContext !== undefined && !backgroundKeeper.isActive()) {
      void backgroundKeeper.start(this.abilityContext);
    }
  }

  private stopBackgroundTask(): void {
    if (this.abilityContext !== undefined && backgroundKeeper.isActive()) {
      void backgroundKeeper.stop(this.abilityContext);
    }
  }

  private registerNetworkListener(): void {
    if (this.netConn !== undefined) {
      return;
    }
    try {
      const conn = connection.createNetConnection();
      conn.register((err) => {
        if (err) {
          console.warn('[YMesh] net connection register failed: ' + JSON.stringify(err));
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
      console.warn('[YMesh] network listener unavailable: ' + (error as Error).message);
    }
  }

  private onNetworkChanged(): void {
    if (this.networkTimer >= 0) {
      clearTimeout(this.networkTimer);
    }
    this.networkTimer = setTimeout(() => {
      this.networkTimer = -1;
      // 网络变化时重置重连退避，让恢复后的网络能及时重连。
      this.retryAttempt = 0;
      this.tryReconnectIfNeeded();
    }, 900);
  }

  private showStoreToast(message: Resource): void {
    if (this.abilityContext === undefined) {
      return;
    }
    try {
      window.getLastWindow(this.abilityContext).then((win) => {
        win.getUIContext().getPromptAction().showToast({ message: message, duration: 2500 });
      }).catch(() => {});
    } catch (error) {
      // 提示失败不影响主流程。
    }
  }

  /** 手动断开只代表本机离线；其他节点的在线状态保持上次从控制面拿到的真实值。 */
  private markSelfOfflineIn(draft: MeshSnapshot): void {
    const updated: MeshDevice[] = [];
    for (let i = 0; i < draft.devices.length; i++) {
      const d = draft.devices[i];
      if (d.isSelf === true) {
        updated.push({
          id: d.id,
          name: d.name,
          platform: d.platform,
          kind: d.kind,
          ip: d.ip,
          dnsName: d.dnsName,
          online: false,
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

  private clearRetryTimer(): void {
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
  }

  /** 指数退避重连：2.5s 起步、上限 30s、最多 8 次；用户操作或网络变化会重置计数。 */
  private scheduleRetry(): void {
    this.clearRetryTimer();
    if (this.retryAttempt >= RETRY_MAX_ATTEMPTS) {
      console.warn('[YMesh] auto reconnect attempts exhausted: ' + this.retryAttempt);
      return;
    }
    const delay = Math.min(RETRY_BASE_MS * Math.pow(2, this.retryAttempt), RETRY_MAX_MS);
    this.retryAttempt++;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = -1;
      this.tryReconnectIfNeeded();
    }, delay);
  }

  private tryReconnectIfNeeded(): void {
    if (this.desiredConnected && this.state.autoReconnect && this.state.loginStage === LoginStage.SignedIn &&
      this.state.connection === ConnectionState.Disconnected && !this.vpnActive) {
      this.startConnection();
    }
  }

  private startVpnSession(): void {
    if (this.abilityContext === undefined || this.tunAddress.length === 0) {
      this.vpnActive = false;
      if (this.state.connection !== ConnectionState.Disconnected) {
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnected;
        });
      }
      return;
    }
    this.stopPolling();
    const runId = ++this.coreGeneration;
    this.vpnActive = true;
    this.startPolling(runId, 'vpn');
    void this.sendConnectCommand(runId);
  }

  private async sendConnectCommand(runId: number): Promise<void> {
    const ok = await this.connectViaExtension();
    if (ok || runId !== this.coreGeneration) {
      return;
    }
    this.stopPolling();
    this.vpnActive = false;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Disconnected;
      draft.connectionCached = false;
      this.markSelfOfflineIn(draft);
    });
    this.showStoreToast($r('app.string.toast_vpn_start_failed'));
    if (this.desiredConnected && this.state.autoReconnect) {
      this.scheduleRetry();
    }
  }

  /** 通过本地 socket 让扩展进程挂载 TUN 并开始连接；必要时先拉起预热扩展。 */
  private async connectViaExtension(): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return false;
    }
    const rpc = CoreRpc.getInstance();
    for (let attempt = 0; attempt < 45; attempt++) {
      try {
        if (!rpc.isConnected()) {
          await rpc.connect(ctx.filesDir);
        }
        const reply = await rpc.request('connect', CONNECT_RPC_TIMEOUT_MS);
        if (reply === 'OK') {
          this.warmStarted = true;
          return true;
        }
        if (reply.startsWith('ERR:')) {
          console.warn('[YMesh] extension connect failed: ' + reply);
          return false;
        }
      } catch (error) {
        await rpc.close();
        if (attempt % 10 === 0) {
          await VpnController.start(ctx);
        }
        await this.wait(120);
      }
    }
    return false;
  }

  private async sendDisconnectCommand(): Promise<void> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return;
    }
    const rpc = CoreRpc.getInstance();
    let lastError = '';
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        if (!rpc.isConnected()) {
          await rpc.connect(ctx.filesDir);
        }
        const reply = await rpc.request('disconnect', 4000);
        if (reply === 'OK') {
          return;
        }
        lastError = reply;
        break;
      } catch (error) {
        lastError = (error as Error).message;
        await rpc.close();
      }
    }
    console.warn('[YMesh] extension disconnect failed: ' + lastError);
    await this.releaseWarmCore();
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    this.pollRunId = -1;
    this.pollMode = '';
  }

  /** 仅打开官方 HTTPS 授权链接到系统浏览器，不在应用内嵌登录页。 */
  openAuthExternally(): void {
    const url = this.state.authUrl;
    if (!isHttpsUrl(url) || this.abilityContext === undefined) {
      return;
    }
    this.openedAuthUrl = url;
    try {
      this.abilityContext.openLink(url).catch((error: Error) => {
        console.warn('[YMesh] open auth url failed: ' + error.message);
      });
    } catch (error) {
      console.warn('[YMesh] open auth url failed: ' + (error as Error).message);
    }
  }

  private pollTick(): void {
    const runId = this.pollRunId;
    const mode = this.pollMode;
    if (runId < 0 || runId !== this.coreGeneration) {
      this.stopPolling();
      return;
    }
    if (mode === 'vpn') {
      if (this.abilityContext === undefined) {
        return;
      }
      const status = NativeCore.readStatusFile(this.abilityContext.filesDir);
      if (status.phase !== this.lastPhase) {
        this.lastPhase = status.phase;
        console.info('[YMesh] vpn core phase=' + status.phase + ' error=' + status.error + ' cached=' + status.cached);
      }
      if (status.phase === 'authorized') {
        if (status.cached) {
          this.applyCachedStatus(runId, status);
        } else {
          this.applyCoreStatus(runId, status);
        }
        return;
      }
      if (status.phase === 'authorizing') {
        this.stopPolling();
        this.vpnActive = false;
        this.coreGeneration++;
        void this.clearSessionAndSignOut('session_expired');
        return;
      }
      if (status.phase === 'error') {
        const code = status.error.split('|')[0];
        this.stopPolling();
        this.vpnActive = false;
        this.coreGeneration++;
        void this.releaseWarmCore();
        void this.saveString(KEY_LAST_ERROR, status.error);
        this.mutate((draft: MeshSnapshot): void => {
          draft.connection = ConnectionState.Disconnected;
          draft.connectionCached = false;
          draft.loginError = code;
          this.markSelfOfflineIn(draft);
        });
        if (code === 'network' || code === 'timeout' || code === 'connection_reset') {
          this.showStoreToast($r('app.string.login_err_network'));
        } else {
          this.showStoreToast($r('app.string.toast_vpn_start_failed'));
        }
        if (this.desiredConnected && this.state.autoReconnect) {
          this.scheduleRetry();
        }
      }
      return;
    }
    const status: CoreStatus = NativeCore.status();
    if (status.phase !== this.lastPhase) {
      this.lastPhase = status.phase;
      console.info('[YMesh] core phase=' + status.phase + ' error=' + status.error);
    }
    const code = status.error.split('|')[0];
    if (mode === 'browser') {
      if (status.phase === 'authorizing') {
        if (status.authUrl.length > 0 && status.authUrl !== this.state.authUrl) {
          this.mutate((draft: MeshSnapshot): void => {
            draft.authUrl = status.authUrl;
          });
        }
        // 授权链接到手后自动交给系统浏览器打开一次；之后由等待卡片上的按钮重新打开。
        if (this.state.authUrl.length > 0 && this.state.authUrl !== this.openedAuthUrl) {
          this.openAuthExternally();
        }
        return;
      }
      if (status.phase === 'authorized') {
        void this.enterVpnAfterUiAuth(runId, 'browser', status);
        return;
      }
      if (status.phase === 'error') {
        this.stopPolling();
        this.stopBackgroundTask();
        this.coreGeneration++;
        NativeCore.stop();
        void this.saveString(KEY_LAST_ERROR, status.error);
        this.mutate((draft: MeshSnapshot): void => {
          draft.loginStage = LoginStage.SignedOut;
          draft.authUrl = '';
          draft.loginError = code;
        });
      }
      return;
    }
    // session mode: UI-process core used for login fallback before handing over to the VPN extension
    if (status.phase === 'authorized') {
      const current = this.state.account;
      void this.enterVpnAfterUiAuth(runId, current !== null ? current.loginMethod : 'browser', status);
      return;
    }
    if (status.phase === 'authorizing') {
      this.stopPolling();
      this.coreGeneration++;
      NativeCore.stop();
      void this.clearSessionAndSignOut('session_expired');
      return;
    }
    if (status.phase === 'error') {
      this.stopPolling();
      this.stopBackgroundTask();
      this.coreGeneration++;
      NativeCore.stop();
      void this.saveString(KEY_LAST_ERROR, status.error);
      this.mutate((draft: MeshSnapshot): void => {
        draft.connection = ConnectionState.Disconnected;
        draft.loginError = code;
      });
      if (this.desiredConnected && this.state.autoReconnect) {
        this.scheduleRetry();
      }
    }
  }

  private deviceSignature(devices: MeshDevice[]): string {
    let signature = '';
    for (let i = 0; i < devices.length; i++) {
      const item = devices[i];
      signature += item.id + '|' + item.name + '|' + item.ip + '|' + (item.online ? '1' : '0') + '|' +
        (item.isSelf === true ? '1' : '0') + '|' + item.latencyMs + '|' + item.dnsName + '|' +
        item.lastSeen + '|' + item.keyExpiry + ';';
    }
    return signature;
  }

  /** 账号登录名（邮箱，与 Tailscale 网页端一致），缺失时退回节点主机名。 */
  private accountEmail(status: CoreStatus): string {
    if (status.loginName.length > 0) {
      return status.loginName;
    }
    return status.hostname.length > 0 ? status.hostname : DEFAULT_HOSTNAME;
  }

  private mapCoreDevices(status: CoreStatus): MeshDevice[] {
    const nowLabel = this.resourceLabel($r('app.string.device_seen_now'));
    const devices: MeshDevice[] = [];
    const self = status.selfNode;
    if (self !== null) {
      const selfIp = self.ipv4.length > 0 ? self.ipv4 : self.ipv6;
      if (selfIp.length > 0) {
        const selfFallback = self.dnsName.length > 0 ? self.dnsName : selfIp;
        const legacyName = self.hostname.length === 0 || self.hostname === LEGACY_HOSTNAME;
        devices.push({
          id: self.id.length > 0 ? self.id : 'self:' + selfIp,
          name: legacyName ? this.resolveHostname() : self.hostname,
          platform: '',
          kind: DeviceKind.Computer,
          ip: selfIp,
          dnsName: self.dnsName.length > 0 ? self.dnsName : '—',
          online: true,
          latencyMs: self.latencyMs >= 0 ? self.latencyMs : -1,
          lastSeen: nowLabel.length > 0 ? nowLabel : '—',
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
      devices.push({
        id: node.id.length > 0 ? node.id : fallbackName,
        name: node.hostname.length > 0 ? node.hostname : fallbackName,
        platform: '',
        kind: DeviceKind.Computer,
        ip: ip,
        dnsName: node.dnsName.length > 0 ? node.dnsName : '—',
        online: node.online,
        latencyMs: node.latencyMs >= 0 ? node.latencyMs : -1,
        lastSeen: node.online ? (nowLabel.length > 0 ? nowLabel : '—') : '—',
        keyExpiry: node.keyExpiry.length > 0 ? node.keyExpiry : '—',
        isSelf: false
      });
    }
    devices.sort((a: MeshDevice, b: MeshDevice): number => {
      if ((a.isSelf === true) !== (b.isSelf === true)) {
        return a.isSelf === true ? -1 : 1;
      }
      if (a.online !== b.online) {
        return a.online ? -1 : 1;
      }
      return a.name.localeCompare(b.name);
    });
    return devices;
  }

  private parseCachedDevices(raw: string): MeshDevice[] {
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
        out.push({
          id: String(d.id),
          name: String(d.name),
          platform: d.platform !== undefined ? String(d.platform) : '',
          kind: d.kind !== undefined ? d.kind : DeviceKind.Computer,
          ip: String(d.ip),
          dnsName: d.dnsName !== undefined ? String(d.dnsName) : '—',
          online: d.online === true,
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
      console.warn('[YMesh] save device cache failed: ' + (error as Error).message);
    }
  }

  /**
   * 预载缓存状态（cached=true）：只标记“本地会话已恢复、正在确认在线状态”，
   * 不把缓存里的对端在线状态/设备列表当成真实结果展示，也不落盘会话。
   */
  private applyCachedStatus(runId: number, _status: CoreStatus): void {
    if (runId !== this.coreGeneration) {
      return;
    }
    const connectionChanged = this.state.connection !== ConnectionState.Connecting &&
      this.state.connection !== ConnectionState.Connected;
    if (!connectionChanged && this.state.connectionCached) {
      return;
    }
    this.mutate((draft: MeshSnapshot): void => {
      if (connectionChanged) {
        draft.connection = ConnectionState.Connecting;
      }
      draft.connectionCached = true;
    });
  }

  private applyCoreStatus(runId: number, status: CoreStatus): void {
    if (runId !== this.coreGeneration || status.cached) {
      return;
    }
    const devices = this.mapCoreDevices(status);
    const current = this.state.account;
    const loginName = status.loginName.length > 0 || status.hostname.length > 0
      ? this.accountEmail(status) : (current !== null ? current.loginName : DEFAULT_HOSTNAME);
    const displayName = status.displayName.length > 0 ? status.displayName : (current !== null ? current.displayName : '');
    const avatarUrl = status.avatarUrl.length > 0 ? status.avatarUrl : (current !== null ? current.avatarUrl : '');
    const tailnet = status.tailnet.length > 0 ? status.tailnet : (current !== null ? current.tailnet : '');
    const devicesChanged = this.deviceSignature(devices) !== this.deviceSignature(this.state.devices);
    const accountChanged = current === null || current.loginName !== loginName || current.displayName !== displayName ||
      current.avatarUrl !== avatarUrl || current.tailnet !== tailnet;
    const connectionChanged = this.state.connection !== ConnectionState.Connected;
    if (!devicesChanged && !accountChanged && !connectionChanged) {
      this.retryAttempt = 0;
      return;
    }
    this.retryAttempt = 0;
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Connected;
      draft.connectionCached = false;
      if (accountChanged && draft.account !== null) {
        draft.account = {
          loginName: loginName,
          displayName: displayName,
          avatarUrl: avatarUrl,
          tailnet: tailnet,
          loginMethod: draft.account.loginMethod
        };
      }
      if (devicesChanged) {
        draft.devices = devices;
      }
    });
    if (accountChanged && this.state.account !== null) {
      void this.saveSession(this.state.account);
    }
    if (devicesChanged && devices.length > 0) {
      void this.saveDeviceCache(loginName, tailnet, devices);
    }
    if (status.ipv4.length > 0 && this.tunAddress !== status.ipv4) {
      this.tunAddress = status.ipv4;
      void this.saveString(KEY_TUN_ADDRESS, this.tunAddress);
    }
    if (connectionChanged) {
      console.info('[YMesh] connection confirmed');
      this.ensureBackgroundTask();
    }
  }

  /** UI 进程内核完成授权后：保存会话，停稳 UI 内核，把数据面交给 VPN 扩展进程（TUN 模式）接管。 */
  private async enterVpnAfterUiAuth(runId: number, method: string, status: CoreStatus): Promise<void> {
    if (runId !== this.coreGeneration) {
      return;
    }
    const existing = this.state.account;
    const loginName = this.accountEmail(status);
    const displayName = status.displayName.length > 0 ? status.displayName : (existing !== null ? existing.displayName : '');
    const avatarUrl = status.avatarUrl.length > 0 ? status.avatarUrl : (existing !== null ? existing.avatarUrl : '');
    const tailnet = status.tailnet.length > 0 ? status.tailnet : (existing !== null ? existing.tailnet : '');
    const account: MeshAccount = {
      loginName: loginName,
      displayName: displayName,
      avatarUrl: avatarUrl,
      tailnet: tailnet,
      loginMethod: existing !== null && existing.loginMethod.length > 0 && this.state.loginStage === LoginStage.SignedIn
        ? existing.loginMethod : method
    };
    const devices = this.mapCoreDevices(status);
    if (status.ipv4.length > 0) {
      this.tunAddress = status.ipv4;
    }
    this.tunHostname = this.resolveHostname();
    if (this.tunAddress.length > 0) {
      void this.saveString(KEY_TUN_ADDRESS, this.tunAddress);
    }
    void this.saveString(KEY_TUN_HOSTNAME, this.tunHostname);
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedIn;
      draft.connection = ConnectionState.Connecting;
      draft.connectionCached = false;
      draft.account = account;
      draft.devices = devices;
      draft.authUrl = '';
      draft.loginError = '';
    });
    void this.saveSession(account);
    if (devices.length > 0) {
      void this.saveDeviceCache(loginName, tailnet, devices);
    }
    this.stopPolling();
    const handoffId = ++this.coreGeneration;
    // 等待 UI 内核优雅关闭完成后再让扩展进程读取同一份密钥文件，避免跨进程密钥竞态。
    this.openedAuthUrl = '';
    NativeCore.stopAndWait();
    await CoreRpc.getInstance().close();
    setTimeout(() => {
      if (handoffId !== this.coreGeneration) {
        return;
      }
      this.startVpnSession();
    }, 150);
  }

  // ---------- 登录 ----------

  startBrowserAuth(): void {
    if (this.state.loginStage !== LoginStage.SignedOut) {
      return;
    }
    if (this.abilityContext === undefined) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.loginError = 'bridge';
      });
      return;
    }
    this.openedAuthUrl = '';
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.AwaitingBrowser;
      draft.authUrl = '';
      draft.loginError = '';
    });
    const runId = this.launchCore('');
    this.startPolling(runId, 'browser');
  }

  cancelBrowserAuth(): void {
    if (this.state.loginStage !== LoginStage.AwaitingBrowser) {
      return;
    }
    this.coreGeneration++;
    this.stopPolling();
    NativeCore.stop();
    this.openedAuthUrl = '';
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedOut;
      draft.authUrl = '';
    });
  }

  async signInWithAuthKey(key: string): Promise<SignInOutcome> {
    const trimmed = key.trim();
    if (trimmed.length === 0) {
      return { ok: false, message: 'empty' };
    }
    if (!trimmed.startsWith('tskey-auth-')) {
      return { ok: false, message: 'format' };
    }
    if (this.abilityContext === undefined) {
      return { ok: false, message: 'failed' };
    }
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginError = '';
    });
    const runId = this.launchCore(trimmed);
    const deadline = Date.now() + AUTH_KEY_TIMEOUT_MS;
    while (Date.now() < deadline) {
      await this.wait(300);
      if (runId !== this.coreGeneration) {
        return { ok: false, message: 'cancelled' };
      }
      const status = NativeCore.status();
      if (status.phase === 'authorized') {
        void this.enterVpnAfterUiAuth(runId, 'authkey', status);
        return { ok: true, message: '' };
      }
      if (status.phase === 'error') {
        this.coreGeneration++;
        NativeCore.stop();
        void this.saveString(KEY_LAST_ERROR, status.error);
        const errorCode = status.error.split('|')[0];
        if (errorCode === 'authkey_rejected') {
          return { ok: false, message: 'rejected' };
        }
        if (errorCode === 'network' || errorCode === 'timeout' || errorCode === 'connection_reset') {
          return { ok: false, message: 'network' };
        }
        return { ok: false, message: 'failed' };
      }
    }
    this.coreGeneration++;
    NativeCore.stop();
    return { ok: false, message: 'network' };
  }

  async signOut(): Promise<void> {
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.coreGeneration++;
    this.stopPolling();
    this.stopBackgroundTask();
    this.vpnActive = false;
    await this.releaseWarmCore();
    if (this.abilityContext !== undefined) {
      NativeCore.logout(this.abilityContext.filesDir);
    } else {
      NativeCore.stop();
    }
    await this.clearSession();
    this.tunAddress = '';
    this.openedAuthUrl = '';
    void this.saveString(KEY_TUN_ADDRESS, '');
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedOut;
      draft.connection = ConnectionState.Disconnected;
      draft.account = null;
      draft.connectionCached = false;
      draft.devices = [];
      draft.authUrl = '';
      draft.loginError = '';
    });
  }

  private async clearSessionAndSignOut(errorCode: string): Promise<void> {
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.stopBackgroundTask();
    this.stopPolling();
    this.vpnActive = false;
    await this.releaseWarmCore();
    if (this.abilityContext !== undefined) {
      NativeCore.logout(this.abilityContext.filesDir);
    }
    await this.clearSession();
    this.tunAddress = '';
    this.openedAuthUrl = '';
    void this.saveString(KEY_TUN_ADDRESS, '');
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = LoginStage.SignedOut;
      draft.connection = ConnectionState.Disconnected;
      draft.account = null;
      draft.connectionCached = false;
      draft.devices = [];
      draft.authUrl = '';
      draft.loginError = errorCode;
    });
  }

  // ---------- 连接 ----------

  private startConnection(): void {
    if (this.state.loginStage !== LoginStage.SignedIn) {
      return;
    }
    if (this.state.connection !== ConnectionState.Disconnected) {
      return;
    }
    if (this.abilityContext === undefined) {
      return;
    }
    this.desiredConnected = true;
    this.clearRetryTimer();
    this.mutate((draft: MeshSnapshot): void => {
      draft.connection = ConnectionState.Connecting;
      draft.connectionCached = false;
      draft.loginError = '';
    });
    if (this.tunAddress.length > 0) {
      this.startVpnSession();
    } else {
      const runId = this.launchCore('');
      this.startPolling(runId, 'session');
    }
  }

  private disconnectCore(): void {
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.coreGeneration++;
    this.stopPolling();
    this.stopBackgroundTask();
    if (this.vpnActive) {
      this.vpnActive = false;
      if (this.abilityContext !== undefined) {
        void this.sendDisconnectCommand();
      }
    }
    NativeCore.stop();
    if (this.state.connection !== ConnectionState.Disconnected) {
      this.mutate((draft: MeshSnapshot): void => {
        draft.connection = ConnectionState.Disconnected;
        draft.connectionCached = false;
        this.markSelfOfflineIn(draft);
      });
    }
    if (this.appInBackground) {
      void this.releaseWarmCore();
    }
  }

  setConnected(connect: boolean): void {
    if (this.state.loginStage !== LoginStage.SignedIn) {
      return;
    }
    if (!connect) {
      this.disconnectCore();
      return;
    }
    this.retryAttempt = 0;
    this.startConnection();
  }

  cancelConnect(): void {
    if (this.state.connection !== ConnectionState.Connecting) {
      return;
    }
    this.disconnectCore();
  }

  // ---------- 连接选项（持久化，真实内核按此执行） ----------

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
    this.mutate((draft: MeshSnapshot): void => {
      draft.backgroundKeepAlive = enabled;
    });
    if (!enabled) {
      this.stopBackgroundTask();
    } else {
      this.ensureBackgroundTask();
    }
    void this.saveBool(KEY_KEEP_ALIVE, enabled);
  }

  // ---------- 外观与语言（持久化并立即应用） ----------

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
            name: item.name,
            platform: item.platform,
            kind: item.kind,
            ip: item.ip,
            dnsName: item.dnsName,
            online: item.online,
            latencyMs: item.latencyMs,
            lastSeen: item.online ? nowLabel : '—',
            keyExpiry: item.keyExpiry,
            isSelf: item.isSelf === true
          });
        }
        draft.devices = updated;
      }
    });
    void this.saveString(KEY_LANGUAGE, language);
  }

  // ---------- 设备管理（Tailscale API） ----------

  async setApiCredentials(clientId: string, clientSecret: string): Promise<void> {
    const id = clientId.trim();
    const secret = clientSecret.trim();
    this.apiClientId = id;
    this.apiClientSecret = secret;
    await this.saveString(KEY_API_CLIENT_ID, id);
    if (secret.length > 0) {
      const stored = await saveApiSecret(secret);
      // 资产库不可用时降级把 Secret 保存在应用私有 preferences（沙箱内），保证设备管理仍可用；
      // 这是有意的取舍：下次保存/迁移成功后会清空明文副本。
      await this.saveString(KEY_API_CLIENT_SECRET, stored ? '' : secret);
    } else {
      await removeApiSecret();
      await this.saveString(KEY_API_CLIENT_SECRET, '');
    }
    this.mutate((draft: MeshSnapshot): void => {
      draft.apiConfigured = id.length > 0 && secret.length > 0;
    });
  }

  backupIdentity(): boolean {
    if (this.abilityContext === undefined) {
      return false;
    }
    return NativeCore.backupIdentity(this.abilityContext.filesDir);
  }

  /**
   * 恢复节点身份：先停稳扩展/内核再写入，成功后清除旧账号状态、设备缓存与 TUN 地址；
   * 原本已登录时用恢复后的身份重新走一次 session 连接刷新账号与设备。
   */
  async restoreIdentity(): Promise<boolean> {
    const ctx = this.abilityContext;
    if (ctx === undefined) {
      return false;
    }
    const wasSignedIn = this.state.loginStage === LoginStage.SignedIn;
    this.desiredConnected = false;
    this.clearRetryTimer();
    this.retryAttempt = 0;
    this.coreGeneration++;
    this.stopPolling();
    this.vpnActive = false;
    await this.releaseWarmCore();
    const ok = NativeCore.restoreIdentity(ctx.filesDir);
    if (!ok) {
      if (wasSignedIn) {
        this.warmUpCore();
      }
      return false;
    }
    await this.clearCachedAccountData();
    this.tunAddress = '';
    this.openedAuthUrl = '';
    this.mutate((draft: MeshSnapshot): void => {
      draft.loginStage = wasSignedIn ? LoginStage.SignedIn : LoginStage.SignedOut;
      draft.connection = ConnectionState.Disconnected;
      draft.connectionCached = false;
      draft.account = null;
      draft.devices = [];
      draft.authUrl = '';
      draft.loginError = '';
    });
    if (wasSignedIn) {
      this.startConnection();
    }
    return true;
  }

  async clearApiCredentials(): Promise<void> {
    this.apiClientId = '';
    this.apiClientSecret = '';
    await removeApiSecret();
    await this.saveString(KEY_API_CLIENT_ID, '');
    await this.saveString(KEY_API_CLIENT_SECRET, '');
    this.mutate((draft: MeshSnapshot): void => {
      draft.apiConfigured = false;
    });
  }

  /** 删除设备：需要 OAuth client（devices:core）。返回 ok / no_credentials / self / failed。 */
  async deleteDevice(deviceId: string): Promise<string> {
    if (this.apiClientId.length === 0 || this.apiClientSecret.length === 0) {
      return 'no_credentials';
    }
    for (let i = 0; i < this.state.devices.length; i++) {
      const d = this.state.devices[i];
      if (d.id === deviceId && d.isSelf === true) {
        return 'self';
      }
    }
    const result = await TailscaleApi.deleteDevice(this.apiClientId, this.apiClientSecret, deviceId);
    if (result !== 'ok') {
      return result;
    }
    this.mutate((draft: MeshSnapshot): void => {
      const kept: MeshDevice[] = [];
      for (let i = 0; i < draft.devices.length; i++) {
        if (draft.devices[i].id !== deviceId) {
          kept.push(draft.devices[i]);
        }
      }
      draft.devices = kept;
    });
    return 'ok';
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
      console.warn('[YMesh] save preference failed: ' + (error as Error).message);
    }
  }

  private async saveString(key: string, value: string): Promise<void> {
    if (this.prefs === undefined) {
      return;
    }
    try {
      await this.prefs.put(key, value);
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] save preference failed: ' + (error as Error).message);
    }
  }

  private async saveSession(account: MeshAccount): Promise<void> {
    if (this.prefs === undefined) {
      return;
    }
    try {
      await this.prefs.put(KEY_SIGNED_IN, true);
      await this.prefs.put(KEY_LOGIN_NAME, account.loginName);
      await this.prefs.put(KEY_DISPLAY_NAME, account.displayName);
      await this.prefs.put(KEY_AVATAR_URL, account.avatarUrl);
      await this.prefs.put(KEY_TAILNET, account.tailnet);
      await this.prefs.put(KEY_METHOD, account.loginMethod);
      await this.prefs.put(KEY_SESSION_REAL, true);
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] save session failed: ' + (error as Error).message);
    }
  }

  private async clearSession(): Promise<void> {
    if (this.prefs === undefined) {
      return;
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
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] clear session failed: ' + (error as Error).message);
    }
  }

  /** 恢复身份后清除账号字段与设备缓存，等待新身份的 session 连接重新填充。 */
  private async clearCachedAccountData(): Promise<void> {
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
      await this.prefs.flush();
    } catch (error) {
      console.warn('[YMesh] clear account cache failed: ' + (error as Error).message);
    }
  }
}
