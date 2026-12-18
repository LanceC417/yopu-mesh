import { VpnExtensionAbility } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

// TODO(阶段1止损门): TUN fd 与 tailscale-rs 用户态 socket 层桥接在此实现。
export default class YMeshVpnExtensionAbility extends VpnExtensionAbility {
  onCreate(): void {
    hilog.info(0x0000, 'YMesh', 'VpnExtensionAbility onCreate');
  }
}
