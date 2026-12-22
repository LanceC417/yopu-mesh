import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension } from '@kit.NetworkKit';

export interface VpnStartResult {
  ok: boolean;
  /** failed / denied / occupied */
  code: string;
}

export const VPN_HOSTNAME_PARAM: string = 'ymesh_hostname';

/** 负责从 UI 进程拉起/停止 VpnExtensionAbility；本次挂载所需参数通过受控启动参数传递，不从偏好跨进程读取。 */
export class VpnController {
  private static want(context: common.UIAbilityContext, hostname: string): Want {
    const want: Want = {
      bundleName: context.applicationInfo.name,
      abilityName: 'VpnExtensionAbility'
    };
    if (hostname.length > 0) {
      want.parameters = {};
      want.parameters[VPN_HOSTNAME_PARAM] = hostname;
    }
    return want;
  }

  static async start(context: common.UIAbilityContext, hostname: string): Promise<VpnStartResult> {
    try {
      await vpnExtension.startVpnExtensionAbility(VpnController.want(context, hostname));
      console.info('[YMesh] VPN extension start requested');
      return { ok: true, code: '' };
    } catch (error) {
      const err = error as BusinessError;
      const code = err.code;
      console.warn('[YMesh] VPN extension start failed code=' + code);
      if (code === 2203001) {
        return { ok: false, code: 'denied' };
      }
      if (code === 2203002) {
        return { ok: false, code: 'occupied' };
      }
      return { ok: false, code: 'failed' };
    }
  }

  static async stop(context: common.UIAbilityContext): Promise<boolean> {
    return (await VpnController.requestStop(context)) !== 'failed';
  }

  static async requestStop(context: common.UIAbilityContext): Promise<string> {
    try {
      await vpnExtension.stopVpnExtensionAbility(VpnController.want(context, ''));
      return 'accepted';
    } catch (error) {
      const err = error as BusinessError;
      if (err.code === 16000001) {
        return 'absent';
      }
      console.warn('[YMesh] VPN extension stop failed code=' + err.code);
      return 'failed';
    }
  }

  // VOL-AL00 7.0.0.115 的系统库在 VpnObserver 被 GC 时出现 DeleteVpnObserver 崩溃。
  // UI 进程强持有唯一实例。每次操作只注册和注销自己的回调，旧操作不能注销新回调。
  private static authObserver: vpnExtension.VpnObserver | null = null;
  private static authListener: ((granted: boolean) => void) | null = null;

  static watchAuthorization(callback: (granted: boolean) => void): () => void {
    const listener = (granted: boolean): void => {
      if (VpnController.authListener === listener) {
        callback(granted);
      }
    };
    VpnController.authListener = listener;
    try {
      if (VpnController.authObserver === null) {
        VpnController.authObserver = vpnExtension.createVpnObserver();
      }
      VpnController.authObserver.onAuthorizationResult(listener);
    } catch (error) {
      VpnController.authListener = null;
      console.warn('[YMesh] vpn auth observer unavailable code=' + (error as BusinessError).code);
    }
    return (): void => {
      if (VpnController.authListener !== listener) {
        return;
      }
      VpnController.authListener = null;
      try {
        VpnController.authObserver?.offAuthorizationResult(listener);
      } catch (error) {
        console.warn('[YMesh] vpn auth listener removal failed');
      }
    };
  }
}
