import { ConnectionState } from '../engine/MeshTypes';

/** 状态卡连接开关：连通绿、连接中琥珀、未连接深灰；连接中再次点按即取消。 */
@Component
export struct PowerSwitch {
  @Prop connection: ConnectionState = ConnectionState.Disconnected;
  onToggle: () => void = () => {};

  private inTransition(): boolean {
    return this.connection === ConnectionState.Connecting || this.connection === ConnectionState.Disconnecting;
  }

  private trackColor(): ResourceColor {
    if (this.connection === ConnectionState.Connected) {
      return $r('app.color.brand_signal');
    }
    if (this.inTransition()) {
      return $r('app.color.state_connecting_dot');
    }
    return $r('app.color.switch_off_bg');
  }

  private thumbColor(): ResourceColor {
    if (this.connection === ConnectionState.Connected) {
      return $r('app.color.brand_on');
    }
    if (this.inTransition()) {
      return $r('app.color.switch_thumb_connecting');
    }
    return $r('app.color.switch_thumb');
  }

  private trackBorderColor(): ResourceColor {
    if (this.connection === ConnectionState.Connected) {
      return $r('app.color.switch_border_on');
    }
    if (this.inTransition()) {
      return $r('app.color.switch_border_connecting');
    }
    return $r('app.color.switch_border_off');
  }

  private accessibilityLabel(): Resource {
    if (this.connection === ConnectionState.Connected) {
      return $r('app.string.power_disconnect');
    }
    if (this.connection === ConnectionState.Connecting) {
      return $r('app.string.power_cancel');
    }
    if (this.connection === ConnectionState.Disconnecting) {
      return $r('app.string.state_disconnecting');
    }
    return $r('app.string.power_connect');
  }

  build() {
    Row() {
      Row() {
        Row()
          .width(24)
          .height(24)
          .borderRadius(12)
          .backgroundColor(this.thumbColor())
          .translate({ x: this.connection === ConnectionState.Connected ? 24 : 0 })
          .animation({ duration: 260, curve: Curve.EaseOut })
      }
      .width(56)
      .height(32)
      .padding({ left: 4, right: 4 })
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Start)
      .borderRadius(16)
      .backgroundColor(this.trackColor())
      .border({ width: 1, color: this.trackBorderColor() })
    }
    .width(64)
    .height(48)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.onToggle();
    })
    .accessibilityGroup(true)
    .accessibilityText(this.accessibilityLabel())
    .accessibilityDescription($r('app.string.power_hint'))
    .focusable(true)
  }
}
