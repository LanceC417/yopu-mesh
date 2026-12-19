import { Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NativeCore } from '../engine/NativeCore';
import { WarmCommandHandler, WarmSocketServer } from './WarmService';

const TAG = 'YMeshVpn';
const DOMAIN = 0x0000;
const STORE_NAME = 'ymesh_store';
const DEFAULT_TUN_IP = '100.64.0.1';
const DEFAULT_HOSTNAME = 'ymesh';

/**
 * 系统 VPN 扩展（全预热版，借鉴 ClashH）：
 * - onCreate 启动并预热 tailscale-rs 内核（控制面在线、DERP/路径/隧道会话就绪），但不创建 TUN；
 * - UI 通过本地 socket 发 `connect` 时才创建系统 VPN 并把 TUN fd 挂到预热内核上，数据面立即接管；
 * - `disconnect` 只销毁 VPN 连接并卸载 TUN，内核与控制面保持预热态（重连直接挂回）；
 * - 退到后台或退出登录时由 UI 释放扩展（onDestroy 停止内核 → 本机离线）。
 */
export default class YMeshVpnExtensionAbility extends VpnExtensionAbility implements WarmCommandHandler {
  private vpnConnection: vpnExtension.VpnConnection | undefined = undefined;
  private tunFd: number = -1;
  private vpnActive: boolean = false;
  private socketServer: WarmSocketServer | null = null;
  private dataDir: string = '';
  private hostname: string = DEFAULT_HOSTNAME;
  private busy: boolean = false;

  private readPref(key: string, fallback: string): string {
    try {
      const prefs = preferences.getPreferencesSync(this.context, { name: STORE_NAME });
      const value = String(prefs.getSync(key, fallback));
      return value.length > 0 ? value : fallback;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'read pref failed key=%{public}s', key);
      return fallback;
    }
  }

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

  async handleCommand(command: string): Promise<string> {
    if (command === 'ping') {
      return 'OK';
    }
    if (this.busy) {
      return 'ERR:busy';
    }
    this.busy = true;
    try {
      if (command === 'connect') {
        return await this.connectVpn();
      }
      if (command === 'disconnect') {
        return await this.disconnectVpn();
      }
      return 'ERR:unknown';
    } catch (error) {
      const err = error as Error;
      const message = err.message !== undefined && err.message.length > 0 ? err.message : 'failed';
      hilog.error(DOMAIN, TAG, 'command %{public}s failed: %{public}s', command, message);
      return 'ERR:' + message;
    } finally {
      this.busy = false;
    }
  }

  private async connectVpn(): Promise<string> {
    if (this.vpnActive && this.vpnConnection !== undefined) {
      return 'OK';
    }
    if (this.dataDir.length === 0) {
      return 'ERR:nodir';
    }
    // 预热内核若已失败退出（例如启动时无网络），先重新拉起再挂载 TUN。
    const warmStatus = NativeCore.readStatusFile(this.dataDir);
    if (warmStatus.phase === 'error' || warmStatus.phase === 'idle') {
      NativeCore.warmStart(this.dataDir, this.hostname);
    }
    const address = this.readPref('tun_address', DEFAULT_TUN_IP);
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
      fd = await connection.create(config);
    } catch (error) {
      this.vpnConnection = undefined;
      throw error as Error;
    }
    if (fd < 0) {
      try {
        connection.destroy();
      } catch (error) {
        // 忽略。
      }
      this.vpnConnection = undefined;
      return 'ERR:create';
    }
    const attached = NativeCore.attachTun(fd);
    if (!attached) {
      try {
        connection.destroy();
      } catch (error) {
        // 忽略。
      }
      this.vpnConnection = undefined;
      return 'ERR:attach';
    }
    this.tunFd = fd;
    this.vpnActive = true;
    hilog.info(DOMAIN, TAG, 'VPN created via warm core, tunFd=%{public}d', fd);
    return 'OK';
  }

  private async disconnectVpn(): Promise<string> {
    if (!this.vpnActive) {
      return 'OK';
    }
    this.vpnActive = false;
    this.tunFd = -1;
    // 只卸载 TUN：内核、控制面与隧道会话保留为预热态（重连可直接挂回）。
    NativeCore.detachTun();
    try {
      if (this.vpnConnection !== undefined) {
        this.vpnConnection.destroy();
      }
    } catch (error) {
      // 忽略销毁异常。
    }
    this.vpnConnection = undefined;
    hilog.info(DOMAIN, TAG, 'VPN disconnected; core back to warm');
    return 'OK';
  }

  async onCreate(want: Want): Promise<void> {
    let dataDir = '';
    try {
      dataDir = this.context.filesDir;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'read filesDir failed');
    }
    this.dataDir = dataDir;
    this.hostname = this.readPref('tun_hostname', DEFAULT_HOSTNAME);
    hilog.info(DOMAIN, TAG, 'onCreate (warm) hostname=%{public}s dir=%{public}s', this.hostname, dataDir);
    if (dataDir.length > 0) {
      NativeCore.warmStart(dataDir, this.hostname);
    }
    this.socketServer = new WarmSocketServer(this.context, this);
    try {
      await this.socketServer.start();
    } catch (error) {
      const err = error as Error;
      hilog.error(DOMAIN, TAG, 'warm socket start failed: %{public}s', err.message !== undefined ? err.message : '');
    }
  }

  async onDestroy(): Promise<void> {
    hilog.info(DOMAIN, TAG, 'onDestroy tunFd=%{public}d', this.tunFd);
    this.vpnActive = false;
    this.tunFd = -1;
    try {
      if (this.socketServer !== null) {
        await this.socketServer.stop();
      }
    } catch (error) {
      // 忽略。
    }
    this.socketServer = null;
    try {
      NativeCore.stop();
    } catch (error) {
      // 忽略停止异常。
    }
    try {
      if (this.vpnConnection !== undefined) {
        this.vpnConnection.destroy();
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'VPN destroy failed');
    }
    this.vpnConnection = undefined;
  }
}
