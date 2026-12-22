import { Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NativeCore } from '../engine/NativeCore';
import { WarmCommandHandler, WarmSocketServer } from './WarmService';
import { parseOperationId } from '../common/OpId';
import { isValidHostname, isValidTunAddress } from '../common/VpnParams';
import { VPN_HOSTNAME_PARAM } from '../common/VpnController';

const TAG = 'YMeshVpn';
const DOMAIN = 0x0000;
const WARM_READY_TIMEOUT_MS = 12000;
const WARM_POLL_MS = 100;

/**
 * 系统 VPN 扩展（全预热版）：
 * - onCreate 接收受控启动参数中的主机名并预热 tailscale-rs 内核（不创建 TUN）；
 * - connect 由 UI 通过本地 socket 传递本次操作标识、TUN 地址与主机名，不再跨进程读取默认偏好；
 * - 每个命令校验操作标识新旧：更新的意图立即作废在途旧 connect，旧命令无权改变新连接；
 * - disconnect/release 等待 TUN 卸载与异步 destroy 完成并返回真实结果，任一步失败可重试。
 */
export default class YMeshVpnExtensionAbility extends VpnExtensionAbility implements WarmCommandHandler {
  private vpnConnection: vpnExtension.VpnConnection | undefined = undefined;
  private tunFd: number = -1;
  private vpnActive: boolean = false;
  private activeMountOpId: string = '';
  private activeAddress: string = '';
  private activeHostname: string = '';
  private destroyed: boolean = false;
  private pendingCreate: Promise<number> | null = null;
  private pendingDestroy: Promise<boolean> | null = null;
  private pendingConnect: Promise<string> | null = null;
  private retiredNonces: Set<string> = new Set();
  private socketServer: WarmSocketServer | null = null;
  private dataDir: string = '';
  private warmHostname: string = '';
  private latestOpId: string = '';
  private latestNonce: string = '';
  private latestSeq: number = -1;
  private pendingController: string = '';
  private cleanupTask: Promise<string> | null = null;

  private routeConfig(gateway: string): vpnExtension.RouteInfo {
    return {
      interface: 'ymesh-tun',
      destination: {
        address: { address: '100.64.0.0', family: 1 },
        prefixLength: 10
      },
      gateway: { address: gateway, family: 1 },
      hasGateway: false,
      isDefaultRoute: false
    };
  }

  /** 日志只记录白名单内的命令名，绝不打印客户端原始输入、地址、主机名或凭据。 */
  private commandLabel(command: string): string {
    const space = command.indexOf(' ');
    const head = space > 0 ? command.substring(0, space) : command;
    if (head === 'ping' || head === 'connect' || head === 'disconnect' || head === 'release' ||
      head === 'refresh') {
      return head;
    }
    return 'unknown';
  }

  /** 收到新意图时立即更新最新操作标识，使在途旧操作尽快失效。 */
  noteIncoming(opId: string, head: string): void {
    if (head !== 'connect' && head !== 'disconnect' && head !== 'release') {
      return;
    }
    if (this.destroyed) {
      return;
    }
    const parsed = parseOperationId(opId);
    if (parsed === null) {
      return;
    }
    let newer = false;
    if (this.latestOpId.length === 0) {
      newer = true;
    } else if (parsed.nonce === this.latestNonce) {
      // 同一 UI 进程：只按进程内递增序号排序，不依赖墙钟，时钟回拨也不影响。
      newer = parsed.seq > this.latestSeq;
    } else if (this.retiredNonces.has(parsed.nonce)) {
      // 已被替换的旧 UI 实例迟到命令，一律不得覆盖当前意图。
      newer = false;
    } else {
      // 跨进程交接只接受已查询过本实例状态的控制端。
      newer = parsed.nonce === this.pendingController;
    }
    if (newer) {
      if (this.latestNonce.length > 0 && parsed.nonce !== this.latestNonce) {
        this.retiredNonces.add(this.latestNonce);
      }
      this.latestOpId = opId;
      this.latestNonce = parsed.nonce;
      this.latestSeq = parsed.seq;
      if (this.pendingController === parsed.nonce) {
        this.pendingController = '';
      }
    }
  }

  private isIntentCurrent(opId: string): boolean {
    if (this.destroyed || this.latestOpId.length === 0 || opId !== this.latestOpId) {
      return false;
    }
    const parsed = parseOperationId(opId);
    return parsed !== null && parsed.nonce === this.latestNonce && parsed.seq === this.latestSeq;
  }

  private wait(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  async handleCommand(command: string, opId: string): Promise<string> {
    if (command === 'ping') {
      return 'OK';
    }
    if (command === 'refresh') {
      return NativeCore.refreshNow() ? 'OK' : 'ERR:refresh';
    }
    if (command === 'inspect') {
      if (!this.destroyed && /^[a-z0-9]{4,32}-0-0$/.test(opId)) {
        const nonce = opId.split('-')[0];
        if (nonce !== this.latestNonce && !this.retiredNonces.has(nonce)) {
          this.pendingController = nonce;
        }
      }
      if (this.destroyed || !this.vpnActive || this.tunFd < 0 || this.vpnConnection === undefined ||
        this.cleanupTask !== null || this.activeMountOpId.length === 0) {
        return 'IDLE';
      }
      return 'OK ' + this.activeMountOpId + ' ' + this.activeAddress + ' ' + this.activeHostname;
    }
    if (!this.isIntentCurrent(opId)) {
      return 'ERR:superseded';
    }
    try {
      if (command.startsWith('connect ')) {
        const task = this.connectVpn(opId, command);
        this.pendingConnect = task;
        try {
          return await task;
        } finally {
          if (this.pendingConnect === task) {
            this.pendingConnect = null;
          }
        }
      }
      if (command === 'disconnect') {
        return await this.disconnectVpn();
      }
      if (command === 'release') {
        return await this.releaseVpn();
      }
      return 'ERR:unknown';
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'command %{public}s failed code=%{public}d', this.commandLabel(command), err.code);
      return 'ERR:failed';
    }
  }

  private parseConnectArgs(command: string): string[] | null {
    const parts = command.split(' ');
    if (parts.length !== 3 || parts[0] !== 'connect') {
      return null;
    }
    if (!isValidTunAddress(parts[1]) || !isValidHostname(parts[2])) {
      return null;
    }
    return [parts[1], parts[2]];
  }

  /** 确保预热内核就绪且使用本次主机名；重启必须等待旧内核确认停稳，且全程响应旧操作失效。 */
  private async ensureWarm(hostname: string, opId: string): Promise<string> {
    if (this.dataDir.length === 0) {
      return 'ERR:nodir';
    }
    const deadline = Date.now() + WARM_READY_TIMEOUT_MS;
    let restarted = false;
    while (Date.now() < deadline) {
      if (!this.isIntentCurrent(opId)) {
        return 'ERR:superseded';
      }
      const status = NativeCore.status();
      const phase = status.phase;
      if ((phase === 'warm' || phase === 'authorized') && this.warmHostname === hostname) {
        return 'OK';
      }
      const needsRestart = this.warmHostname !== hostname || phase === 'error' || phase === 'idle' ||
        phase.length === 0;
      if (needsRestart) {
        if (restarted) {
          return 'ERR:warm';
        }
        // 更换主机名或上次启动失败：先确认旧内核停稳，再按本次参数重新预热。
        if (!(await NativeCore.stopAndWaitAsync())) {
          return 'ERR:stop';
        }
        if (!this.isIntentCurrent(opId)) {
          return 'ERR:superseded';
        }
        await NativeCore.warmStart(this.dataDir, hostname);
        this.warmHostname = hostname;
        restarted = true;
      }
      await this.wait(WARM_POLL_MS);
    }
    return 'ERR:warm';
  }

  private async bounded<T>(task: Promise<T>, ms: number, fallback: T): Promise<T> {
    let timer = -1;
    const timeout = new Promise<T>((resolve: (value: T) => void): void => {
      timer = setTimeout(() => resolve(fallback), ms);
    });
    try {
      return await Promise.race([task, timeout]);
    } finally {
      clearTimeout(timer);
    }
  }

  private async destroyConnection(connection: vpnExtension.VpnConnection): Promise<boolean> {
    if (this.pendingCreate !== null) {
      // 未返回的 create 仍持有对象，由它的完成回调销毁。
      return false;
    }
    if (this.pendingDestroy === null) {
      this.pendingDestroy = this.destroyOwned(connection);
    }
    return this.bounded<boolean>(this.pendingDestroy, 5000, false);
  }

  private async destroyOwned(connection: vpnExtension.VpnConnection): Promise<boolean> {
    // 先让调用方保存 Promise，系统同步抛错时也能正确清掉它。
    await Promise.resolve();
    try {
      await connection.destroy();
      if (this.vpnConnection === connection) {
        this.vpnConnection = undefined;
      }
      return true;
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(DOMAIN, TAG, 'vpn destroy failed code=%{public}d', err.code);
      return false;
    } finally {
      this.pendingDestroy = null;
    }
  }

  private async discardLateCreate(task: Promise<number>, connection: vpnExtension.VpnConnection): Promise<void> {
    try {
      await task;
    } catch (error) {
      // 创建失败也需要释放系统连接对象。
    }
    if (this.pendingCreate === task) {
      this.pendingCreate = null;
      await this.destroyConnection(connection);
    }
  }

  private async connectVpn(opId: string, command: string): Promise<string> {
    if (this.destroyed) {
      return 'ERR:superseded';
    }
    const args = this.parseConnectArgs(command);
    if (args === null) {
      return 'ERR:args';
    }
    const address = args[0];
    const hostname = args[1];
    if (this.vpnActive) {
      return this.activeMountOpId === opId ? 'OK' : 'ERR:active';
    }
    if (this.vpnConnection !== undefined || this.tunFd >= 0) {
      // 上次操作可能在 attach 成功后被取消。原生挂载与系统连接必须都已释放。
      const cleanup = await this.cleanupVpn();
      if (cleanup !== 'OK') {
        return cleanup;
      }
    }
    if (this.destroyed || !this.isIntentCurrent(opId)) {
      return 'ERR:superseded';
    }
    const started = Date.now();
    const warm = await this.ensureWarm(hostname, opId);
    const ready = Date.now();
    if (warm !== 'OK') {
      return warm;
    }
    if (this.destroyed || !this.isIntentCurrent(opId)) {
      return 'ERR:superseded';
    }
    const connection = vpnExtension.createVpnConnection(this.context);
    this.vpnConnection = connection;
    const config: vpnExtension.VpnConfig = {
      addresses: [{
        address: { address: address, family: 1 },
        prefixLength: 32
      }],
      routes: [this.routeConfig(address)],
      mtu: 1280,
      isIPv4Accepted: true,
      isIPv6Accepted: false
    };
    let fd = -1;
    try {
      const create = connection.create(config);
      this.pendingCreate = create;
      const timeout = -2;
      fd = await this.bounded<number>(create, 12000, timeout);
      if (fd === timeout) {
        void this.discardLateCreate(create, connection);
        return 'ERR:timeout';
      }
      this.pendingCreate = null;
    } catch (error) {
      this.pendingCreate = null;
      const err = error as BusinessError;
      const code = err.code;
      const destroyed = await this.destroyConnection(connection);
      if (destroyed && this.vpnConnection === connection) {
        this.vpnConnection = undefined;
      }
      if (!destroyed) {
        return 'ERR:destroy';
      }
      if (code === 2203001) {
        return 'ERR:denied';
      }
      if (code === 2203002) {
        return 'ERR:occupied';
      }
      return 'ERR:create';
    }
    if (this.destroyed || !this.isIntentCurrent(opId)) {
      // 创建期间已被更新的意图取代或扩展开始退出：只回收本次创建的 VPN 连接，绝不挂载。
      const destroyed = await this.destroyConnection(connection);
      if (destroyed && this.vpnConnection === connection) {
        this.vpnConnection = undefined;
      }
      return destroyed ? 'ERR:superseded' : 'ERR:destroy';
    }
    if (fd < 0) {
      const destroyed = await this.destroyConnection(connection);
      if (destroyed && this.vpnConnection === connection) {
        this.vpnConnection = undefined;
      }
      return destroyed ? 'ERR:create' : 'ERR:destroy';
    }
    const created = Date.now();
    const attached = await NativeCore.attachTunAsync(fd, opId);
    if (!attached) {
      const destroyed = await this.destroyConnection(connection);
      if (destroyed && this.vpnConnection === connection) {
        this.vpnConnection = undefined;
      }
      return destroyed ? 'ERR:attach' : 'ERR:destroy';
    }
    this.tunFd = fd;
    if (!this.isIntentCurrent(opId)) {
      const cleanup = await this.cleanupVpn();
      return cleanup === 'OK' ? 'ERR:superseded' : cleanup;
    }
    this.vpnActive = true;
    this.activeMountOpId = opId;
    this.activeAddress = address;
    this.activeHostname = hostname;
    hilog.info(DOMAIN, TAG, 'VPN warmMs=%{public}d createMs=%{public}d attachMs=%{public}d',
      ready - started, created - ready, Date.now() - created);
    return 'OK';
  }

  private async cleanupVpn(): Promise<string> {
    if (this.cleanupTask !== null) {
      return this.cleanupTask;
    }
    const task = this.doCleanupVpn();
    this.cleanupTask = task;
    try {
      return await task;
    } finally {
      if (this.cleanupTask === task) {
        this.cleanupTask = null;
      }
    }
  }

  private async doCleanupVpn(): Promise<string> {
    const hadVpn = this.vpnActive || this.vpnConnection !== undefined || this.tunFd >= 0 ||
      this.activeMountOpId.length > 0;
    if (!hadVpn) {
      return 'OK';
    }
    let detachOk = true;
    let destroyOk = true;
    // 任一步失败仍尝试其余必要清理，保留失败原因供重试。
    detachOk = this.tunFd < 0 || await NativeCore.detachTunAsync();
    if (detachOk) {
      this.tunFd = -1;
    }
    const connection = this.vpnConnection;
    if (connection !== undefined) {
      destroyOk = await this.destroyConnection(connection);
      if (destroyOk) {
        this.vpnConnection = undefined;
      }
    }
    if (detachOk && destroyOk) {
      this.vpnActive = false;
      this.tunFd = -1;
      this.vpnConnection = undefined;
      this.activeMountOpId = '';
      this.activeAddress = '';
      this.activeHostname = '';
      hilog.info(DOMAIN, TAG, 'VPN disconnected; core back to warm');
      return 'OK';
    }
    if (!detachOk) {
      return 'ERR:detach';
    }
    return 'ERR:destroy';
  }

  private async disconnectVpn(): Promise<string> {
    return await this.cleanupVpn();
  }

  private async releaseVpn(): Promise<string> {
    const cleanup = await this.cleanupVpn();
    const stopped = (await NativeCore.stopAndWaitAsync());
    if (stopped) {
      this.warmHostname = '';
    }
    hilog.info(DOMAIN, TAG, 'release stopped=%{public}d', stopped ? 1 : 0);
    if (cleanup !== 'OK') {
      return cleanup;
    }
    return stopped ? 'OK' : 'ERR:stop';
  }

  async onCreate(want: Want): Promise<void> {
    let dataDir = '';
    try {
      dataDir = this.context.filesDir;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'read filesDir failed');
    }
    this.dataDir = dataDir;
    let hostname = '';
    try {
      if (want !== undefined && want.parameters !== undefined) {
        const raw = want.parameters[VPN_HOSTNAME_PARAM];
        if (typeof raw === 'string' && isValidHostname(raw)) {
          hostname = raw;
        }
      }
    } catch (error) {
      hostname = '';
    }
    hilog.info(DOMAIN, TAG, 'onCreate');
    this.warmHostname = hostname;
    if (dataDir.length > 0 && hostname.length > 0) {
      await NativeCore.warmStart(dataDir, hostname);
    }
    if (this.destroyed) {
      return;
    }
    this.socketServer = new WarmSocketServer(this.context, this);
    try {
      await this.socketServer.start();
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'warm socket start failed code=%{public}d', err.code);
    }
  }

  async onDestroy(): Promise<void> {
    hilog.info(DOMAIN, TAG, 'onDestroy');
    // 立即拒绝新命令并使当前操作失效；等待在途 connect 自行回收迟到创建后再统一清理。
    this.destroyed = true;
    this.latestOpId = '';
    const pending = this.pendingConnect;
    if (pending !== null) {
      try {
        await pending;
      } catch (error) {
        // 在途连接失败由统一清理处理。
      }
    }
    try {
      const cleanup = await this.cleanupVpn();
      const stopped = (await NativeCore.stopAndWaitAsync());
      if (stopped) {
        this.warmHostname = '';
      }
      hilog.info(DOMAIN, TAG, 'onDestroy cleanup=%{public}s stopped=%{public}d', cleanup, stopped ? 1 : 0);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'onDestroy cleanup failed');
    }
    try {
      if (this.socketServer !== null) {
        await this.socketServer.stop();
      }
    } catch (error) {
      // 忽略。
    }
    this.socketServer = null;
  }
}
