import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';

/** 负责从 UI 进程拉起/停止 VpnExtensionAbility（真正的系统 VPN 与 TUN 在扩展里创建）。 */
export class VpnController {
  private static want(context: common.UIAbilityContext, tunAddress: string): Want {
    return {
      bundleName: context.applicationInfo.name,
      abilityName: 'VpnExtensionAbility',
      parameters: { tunAddress: tunAddress }
    };
  }

  static async start(context: common.UIAbilityContext, tunAddress: string): Promise<boolean> {
    try {
      await vpnExtension.startVpnExtensionAbility(VpnController.want(context, tunAddress));
      console.info('[YMesh] VPN extension start requested');
      return true;
    } catch (error) {
      const err = error as Error;
      console.warn('[YMesh] VPN extension start failed: ' + (err.message !== undefined ? err.message : String(error)));
      return false;
    }
  }

  static async stop(context: common.UIAbilityContext): Promise<void> {
    try {
      await vpnExtension.stopVpnExtensionAbility(VpnController.want(context, ''));
      console.info('[YMesh] VPN extension stop requested');
    } catch (error) {
      const err = error as Error;
      console.warn('[YMesh] VPN extension stop failed: ' + (err.message !== undefined ? err.message : String(error)));
    }
  }
}
