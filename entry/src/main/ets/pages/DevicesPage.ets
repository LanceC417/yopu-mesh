import { pasteboard } from '@kit.BasicServicesKit';
import { showAppToast, showConfirmDialog } from '../common/Popup';
import { localized } from '../common/I18n';
import { PAGE_BOTTOM_GAP, PAGE_MAX_WIDTH, TITLE_ROW_HEIGHT } from '../common/Metrics';
import { controlButtonModifier, navigationTitleOptions } from '../common/Surface';
import {
  ConnectionState,
  DeviceKind,
  initialSnapshot,
  MeshDevice,
  MeshSnapshot
} from '../engine/MeshTypes';
import { MeshStore } from '../engine/MeshStore';
import { PowerSwitch } from '../components/PowerSwitch';
import { AboutPage, SettingsPage } from './SettingsPage';

const COPY_RESET_MS: number = 1800;

/** 详情页信息行：值可能随语言或状态变化，用 @Prop 接收保证刷新。 */
@Component
struct DetailInfoRowView {
  label: Resource = $r('app.string.detail_latency');
  @Prop value: string = '';

  build() {
    Row({ space: 12 }) {
      Text(this.label)
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
      Text(this.value)
        .fontSize(13)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
        .textAlign(TextAlign.End)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 13, bottom: 13 })
    .alignItems(VerticalAlign.Center)
  }
}

/** 主界面「设备」：固定透光顶栏（Logo + 网络名 + 设置入口）、连接状态卡（含连接开关）、设备列表与详情/设置/关于导航栈。 */
@Component
export struct DevicesPage {
  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;
  @StorageProp('appLangCode') appLangCode: string = 'zh';
  @State snapshot: MeshSnapshot = initialSnapshot();
  @State detailOpen: boolean = false;
  @State settingsOpen: boolean = false;
  @State aboutOpen: boolean = false;
  @State selectedDeviceId: string = '';
  @State copiedDeviceId: string = '';
  private readonly store: MeshStore = MeshStore.getInstance();
  private readonly navStack: NavPathStack = new NavPathStack();
  private readonly titleOptions: NavigationTitleOptions = navigationTitleOptions();
  private readonly onSnapshot: (snapshot: MeshSnapshot) => void = (snapshot: MeshSnapshot): void => {
    this.snapshot = snapshot;
  };
  private copyTimer: number = -1;

  aboutToAppear(): void {
    this.snapshot = this.store.getSnapshot();
    this.store.subscribe(this.onSnapshot);
  }

  aboutToDisappear(): void {
    this.store.unsubscribe(this.onSnapshot);
    if (this.copyTimer >= 0) {
      clearTimeout(this.copyTimer);
      this.copyTimer = -1;
    }
  }

  private headerHeight(): number {
    return this.safeTop + TITLE_ROW_HEIGHT;
  }

  private onTogglePower(): void {
    if (this.snapshot.connection === ConnectionState.Connected) {
      this.store.setConnected(false);
    } else if (this.snapshot.connection === ConnectionState.Connecting) {
      this.store.cancelConnect();
    } else {
      this.store.setConnected(true);
    }
  }

  private stateLabel(): Resource {
    if (this.snapshot.connection === ConnectionState.Connected) {
      return $r('app.string.state_connected');
    }
    if (this.snapshot.connection === ConnectionState.Connecting) {
      return $r('app.string.state_connecting');
    }
    return $r('app.string.state_disconnected');
  }

  private stateDetail(): Resource {
    if (this.snapshot.connection === ConnectionState.Connected) {
      return $r('app.string.state_connected_detail');
    }
    if (this.snapshot.connection === ConnectionState.Connecting) {
      if (this.snapshot.connectionCached) {
        return $r('app.string.state_connecting_confirming');
      }
      return $r('app.string.state_connecting_detail');
    }
    return $r('app.string.state_disconnected_detail');
  }

  private stateTitleColor(): ResourceColor {
    if (this.snapshot.connection === ConnectionState.Connected) {
      return $r('app.color.brand_white');
    }
    if (this.snapshot.connection === ConnectionState.Connecting) {
      return $r('app.color.state_connecting_title');
    }
    return $r('app.color.text_secondary');
  }

  private stateDotColor(): ResourceColor {
    if (this.snapshot.connection === ConnectionState.Connected) {
      return $r('app.color.brand_signal');
    }
    if (this.snapshot.connection === ConnectionState.Connecting) {
      return $r('app.color.state_connecting_dot');
    }
    return $r('app.color.dot_offline');
  }

  private stateBorderColor(): ResourceColor {
    if (this.snapshot.connection === ConnectionState.Connected) {
      return $r('app.color.state_connected_border');
    }
    if (this.snapshot.connection === ConnectionState.Connecting) {
      return $r('app.color.state_connecting_border');
    }
    return $r('app.color.state_offline_border');
  }

  private stateGradient(): Array<[ResourceColor, number]> {
    if (this.snapshot.connection === ConnectionState.Connected) {
      return [[$r('app.color.state_grad_connected'), 0.0], [$r('app.color.state_grad_end'), 1.0]];
    }
    if (this.snapshot.connection === ConnectionState.Connecting) {
      return [[$r('app.color.state_grad_connecting'), 0.0], [$r('app.color.state_grad_end'), 1.0]];
    }
    return [[$r('app.color.state_grad_offline'), 0.0], [$r('app.color.state_grad_end'), 1.0]];
  }

  private onlineCount(): number {
    let count = 0;
    const devices = this.snapshot.devices;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].online) {
        count++;
      }
    }
    return count;
  }

  private listMeta(): Resource {
    const online = this.onlineCount();
    const total = this.snapshot.devices.length;
    if (this.snapshot.connection === ConnectionState.Disconnected) {
      return $r('app.string.devices_meta_offline', online);
    }
    return $r('app.string.devices_meta_online', online, total);
  }

  private accountName(): string {
    const account = this.snapshot.account;
    return account !== null ? account.loginName : localized(this.getUIContext(), $r('app.string.settings_not_signed_in'));
  }

  /** 顶栏标题：Tailscale 用户名（邮箱），过长省略，不挤压右侧设置按钮。 */
  /** 断开连接只让本机离线；其他设备保留最近一次从控制面拿到的真实状态与延迟。 */
  private deviceStatusText(device: MeshDevice): Resource {
    return device.online ? $r('app.string.device_online') : $r('app.string.device_offline');
  }

  private deviceShowsOnline(device: MeshDevice): boolean {
    return device.online;
  }

  private deviceLatencyText(device: MeshDevice): string {
    if (!device.online || device.latencyMs < 0) {
      return '—';
    }
    return device.latencyMs + ' ms';
  }

  private accountTitle(): string {
    const account = this.snapshot.account;
    if (account === null) {
      return '';
    }
    const display = account.displayName.trim();
    const login = account.loginName.trim();
    const open = this.appLangCode === 'en' ? ' (' : '（';
    const close = this.appLangCode === 'en' ? ')' : '）';
    if (display.length > 0 && login.length > 0 && display !== login) {
      return display + open + login + close;
    }
    return login.length > 0 ? login : display;
  }

  private async confirmDeleteDevice(device: MeshDevice): Promise<void> {
    const ui = this.getUIContext();
    if (device.isSelf === true) {
      return;
    }
    const confirmed = await showConfirmDialog(ui, {
      title: $r('app.string.delete_device_title'),
      message: $r('app.string.delete_device_message_named', device.name, device.ip),
      cancelText: $r('app.string.common_cancel'),
      confirmText: $r('app.string.delete_device'),
      confirmColor: $r('app.color.danger')
    });
    if (!confirmed) {
      return;
    }
    const result = await this.store.deleteDevice(device.id);
    if (result === 'ok') {
      showAppToast(ui, $r('app.string.toast_device_deleted'));
      this.navStack.pop();
      return;
    }
    if (result === 'no_credentials') {
      showAppToast(ui, $r('app.string.toast_api_not_configured'));
      return;
    }
    if (result === 'unauthorized' || result === 'forbidden') {
      showAppToast(ui, $r('app.string.toast_delete_unauthorized'));
      return;
    }
    if (result === 'network') {
      showAppToast(ui, $r('app.string.toast_delete_network'));
      return;
    }
    showAppToast(ui, $r('app.string.toast_delete_failed'));
  }

  private deviceIcon(kind: DeviceKind): Resource {
    if (kind === DeviceKind.Nas) {
      return $r('sys.symbol.archivebox_fill');
    }
    if (kind === DeviceKind.Phone) {
      return $r('sys.symbol.phone_fill');
    }
    if (kind === DeviceKind.Tablet) {
      return $r('sys.symbol.pad_fill');
    }
    return $r('sys.symbol.computer_fill');
  }

  private deviceKey(device: MeshDevice): string {
    return device.id + ':' + (device.online ? '1' : '0') + ':' + device.latencyMs;
  }

  private deviceA11y(device: MeshDevice): string {
    const ui = this.getUIContext();
    if (device.online) {
      if (device.latencyMs >= 0) {
        return localized(ui, $r('app.string.devices_a11y_online'), device.name, device.latencyMs, device.ip);
      }
      return localized(ui, $r('app.string.devices_a11y_online_simple'), device.name, device.ip);
    }
    return localized(ui, $r('app.string.devices_a11y_offline'), device.name, device.ip);
  }

  private currentDevice(): MeshDevice | null {
    if (this.selectedDeviceId.length === 0) {
      return null;
    }
    const devices = this.snapshot.devices;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].id === this.selectedDeviceId) {
        return devices[i];
      }
    }
    return null;
  }

  private openDevice(device: MeshDevice): void {
    if (this.detailOpen) {
      return;
    }
    this.selectedDeviceId = device.id;
    this.detailOpen = true;
    this.navStack.pushPathByName('device', '');
  }

  private openSettings(): void {
    if (this.settingsOpen) {
      return;
    }
    this.settingsOpen = true;
    this.navStack.pushPathByName('settings', '');
  }

  private openAbout(): void {
    if (this.aboutOpen) {
      return;
    }
    this.aboutOpen = true;
    this.navStack.pushPathByName('about', '');
  }

  private copyIp(device: MeshDevice): void {
    const ui = this.getUIContext();
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, device.ip);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.copiedDeviceId = device.id;
        if (this.copyTimer >= 0) {
          clearTimeout(this.copyTimer);
        }
        this.copyTimer = setTimeout(() => {
          this.copyTimer = -1;
          if (this.copiedDeviceId === device.id) {
            this.copiedDeviceId = '';
          }
        }, COPY_RESET_MS);
        showAppToast(ui, $r('app.string.toast_copied_ip', device.ip));
      }).catch((error: Error) => {
        console.warn('[Devices] copy ip failed: ' + error.message);
        showAppToast(ui, $r('app.string.toast_copy_failed'));
      });
    } catch (error) {
      console.warn('[Devices] copy ip failed: ' + (error as Error).message);
      showAppToast(ui, $r('app.string.toast_copy_failed'));
    }
  }

  @Builder
  BackButton() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph($r('sys.symbol.chevron_left'))
        .fontSize(22)
        .fontColor([$r('app.color.text_primary')])
    }
    .width(40)
    .height(40)
    .padding(0)
    .buttonStyle(ButtonStyleMode.NORMAL)
    .attributeModifier(controlButtonModifier())
    .onClick(() => {
      this.navStack.pop();
    })
    .accessibilityText($r('app.string.common_back'))
    .focusable(true)
  }

  @Builder
  RootTitle() {
    Column() {
      Row({ space: 10 }) {
        Image($r('app.media.startup_logo'))
          .width(44)
          .height(44)
          .objectFit(ImageFit.Contain)
          .interpolation(ImageInterpolation.High)
        Column({ space: 2 }) {
          Text($r('app.string.home_eyebrow'))
            .fontSize(8)
            .fontWeight(FontWeight.Medium)
            .letterSpacing(1.3)
            .fontColor($r('app.color.text_muted'))
            .maxLines(1)
          Text(this.accountTitle())
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand_white'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.gearshape_fill'))
            .fontSize(20)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width(40)
        .height(40)
        .padding(0)
        .buttonStyle(ButtonStyleMode.NORMAL)
        .attributeModifier(controlButtonModifier())
        .onClick(() => {
          this.openSettings();
        })
        .accessibilityText($r('app.string.common_settings'))
        .focusable(true)
      }
      .width('100%')
      .height(TITLE_ROW_HEIGHT)
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(this.headerHeight())
    .padding({ left: 16, right: 10, top: this.safeTop })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  SettingsTitle() {
    Column() {
      Row({ space: 6 }) {
        this.BackButton()
        Text($r('app.string.common_settings'))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
          .maxLines(1)
      }
      .width('100%')
      .height(TITLE_ROW_HEIGHT)
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .padding({ left: 12, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(this.headerHeight())
    .padding({ top: this.safeTop })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  AboutTitle() {
    Column() {
      Row({ space: 6 }) {
        this.BackButton()
        Text($r('app.string.common_about'))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
          .maxLines(1)
      }
      .width('100%')
      .height(TITLE_ROW_HEIGHT)
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .padding({ left: 12, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(this.headerHeight())
    .padding({ top: this.safeTop })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  DetailTitle() {
    Column() {
      Row({ space: 6 }) {
        this.BackButton()
        Text($r('app.string.common_device_detail'))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
          .maxLines(1)
      }
      .width('100%')
      .height(TITLE_ROW_HEIGHT)
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .padding({ left: 12, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(this.headerHeight())
    .padding({ top: this.safeTop })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  StateSection() {
    Column() {
      Row({ space: 8 }) {
        Column() {
          Row({ space: 9 }) {
            Row()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor(this.stateDotColor())
            Text(this.stateLabel())
              .fontSize(28)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.stateTitleColor())
          }
          .alignItems(VerticalAlign.Center)

          Text(this.stateDetail())
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('app.color.text_secondary'))
            .padding({ left: 17 })
            .margin({ top: 3 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        PowerSwitch({
          connection: this.snapshot.connection,
          onToggle: (): void => {
            this.onTogglePower();
          }
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: 18, right: 12, top: 15, bottom: 17 })
      .borderRadius(18)
      .border({ width: 1, color: this.stateBorderColor() })
      .linearGradient({ angle: 135, colors: this.stateGradient() })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: this.headerHeight() + 8 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  SectionHeader() {
    Row() {
      Text($r('app.string.devices_section'))
        .fontSize(12)
        .fontWeight(FontWeight.Bold)
        .letterSpacing(0.3)
        .fontColor($r('app.color.text_primary'))
      Text(this.listMeta())
        .fontSize(10.5)
        .fontColor($r('app.color.text_muted'))
        .layoutWeight(1)
        .textAlign(TextAlign.End)
        .maxLines(1)
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 16, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  DeviceRow(device: MeshDevice, index: number) {
    Column() {
      Column() {
        Row({ space: 10 }) {
          Row() {
            SymbolGlyph(this.deviceIcon(device.kind))
              .fontSize(17)
              .fontColor([this.deviceShowsOnline(device) ? $r('app.color.text_primary') : $r('app.color.text_muted')])
          }
          .width(34)
          .height(34)
          .borderRadius(10)
          .backgroundColor($r('app.color.icon_bg'))
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)

          Column({ space: 2 }) {
            Row({ space: 6 }) {
              Text(device.name)
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.deviceShowsOnline(device) ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
              if (device.isSelf === true) {
                Text($r('app.string.device_this'))
                  .fontSize(10)
                  .fontColor($r('app.color.brand_soft_text'))
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .borderRadius(8)
                  .backgroundColor($r('app.color.brand_tint_bg'))
                  .border({ width: 1, color: $r('app.color.brand_tint_border') })
                  .flexShrink(0)
              }
            }
            .alignItems(VerticalAlign.Center)
            Text(device.ip)
              .fontSize(11)
              .letterSpacing(-0.1)
              .fontColor($r('app.color.text_muted'))
              .maxLines(1)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Column({ space: 2 }) {
            Row({ space: 4 }) {
              Row()
                .width(5)
                .height(5)
                .borderRadius(3)
                .backgroundColor(this.deviceShowsOnline(device) ? $r('app.color.brand_signal') : $r('app.color.dot_offline'))
              Text(this.deviceStatusText(device))
                .fontSize(11)
                .fontColor(this.deviceShowsOnline(device) ? $r('app.color.brand_soft_text') : $r('app.color.text_muted'))
            }
            .alignItems(VerticalAlign.Center)
            Text(this.deviceLatencyText(device))
              .fontSize(10.5)
              .fontColor($r('app.color.text_muted'))
          }
          .alignItems(HorizontalAlign.End)

          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([$r('app.color.text_faint')])
        }
        .width('100%')
        .height(64)
        .padding({ left: 12, right: 10 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.openDevice(device);
        })
        .accessibilityGroup(true)
        .accessibilityText(this.deviceA11y(device))
        .accessibilityDescription($r('app.string.devices_a11y_hint'))
        .focusable(true)

        if (index < this.snapshot.devices.length - 1) {
          Divider()
            .color($r('app.color.hairline'))
            .strokeWidth(1)
            .margin({ left: 56, right: 12 })
        }
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius({
        topLeft: index === 0 ? 16 : 0,
        topRight: index === 0 ? 16 : 0,
        bottomLeft: index === this.snapshot.devices.length - 1 ? 16 : 0,
        bottomRight: index === this.snapshot.devices.length - 1 ? 16 : 0
      })
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16 })
  }

  @Builder
  LoadingDevices() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        LoadingProgress()
          .width(18)
          .height(18)
          .color($r('app.color.brand_signal'))
        Text($r('app.string.devices_loading'))
          .fontSize(12.5)
          .fontColor($r('app.color.text_secondary'))
      }
      .alignItems(VerticalAlign.Center)
      .padding({ top: 4 })

      ForEach([0, 1, 2], (index: number) => {
        Row({ space: 12 }) {
          Row()
            .width(34)
            .height(34)
            .borderRadius(10)
            .backgroundColor($r('app.color.surface_raised'))
          Column({ space: 7 }) {
            Row()
              .width(index === 1 ? 132 : 108)
              .height(12)
              .borderRadius(6)
              .backgroundColor($r('app.color.surface_raised'))
            Row()
              .width(88)
              .height(9)
              .borderRadius(5)
              .backgroundColor($r('app.color.surface_raised'))
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Row()
            .width(36)
            .height(9)
            .borderRadius(5)
            .backgroundColor($r('app.color.surface_raised'))
        }
        .width('100%')
        .height(64)
        .padding({ left: 12, right: 10 })
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(14)
        .alignItems(VerticalAlign.Center)
      }, (index: number): string => 'loading-' + index)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 18, bottom: 18 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  EmptyDevices() {
    Column({ space: 6 }) {
      Text($r('app.string.devices_empty_title'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
      Text($r('app.string.devices_empty_body'))
        .fontSize(12)
        .lineHeight(18)
        .fontColor($r('app.color.text_muted'))
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ left: 32, right: 32, top: 36, bottom: 36 })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  DevicesRoot() {
    Stack({ alignContent: Alignment.Top }) {
      List() {
        ListItem() {
          this.StateSection()
        }
        ListItem() {
          this.SectionHeader()
        }
        if (this.snapshot.devices.length === 0) {
          ListItem() {
            if (this.snapshot.connection !== ConnectionState.Disconnected) {
              this.LoadingDevices()
            } else {
              this.EmptyDevices()
            }
          }
        } else {
          ForEach(this.snapshot.devices, (device: MeshDevice, index: number) => {
            ListItem() {
              this.DeviceRow(device, index)
            }
          }, (device: MeshDevice): string => this.deviceKey(device))
        }
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .contentEndOffset(this.safeBottom + PAGE_BOTTOM_GAP)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  DetailBody(device: MeshDevice) {
    Column({ space: 12 }) {
      Column({ space: 12 }) {
        Row() {
          SymbolGlyph(this.deviceIcon(device.kind))
            .fontSize(28)
            .fontColor([$r('app.color.brand_signal')])
        }
        .width(64)
        .height(64)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_card'))
        .border({ width: 1, color: $r('app.color.card_border') })
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)

        Text(device.name)
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .textAlign(TextAlign.Center)

        if (device.platform.length > 0) {
          Text(device.platform)
            .fontSize(13)
            .fontColor($r('app.color.text_muted'))
            .textAlign(TextAlign.Center)
        }

        Row({ space: 6 }) {
          Row()
            .width(6)
            .height(6)
            .borderRadius(3)
            .backgroundColor(this.deviceShowsOnline(device) ? $r('app.color.brand_signal') : $r('app.color.dot_offline'))
          Text(this.deviceStatusText(device))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.deviceShowsOnline(device) ? $r('app.color.brand_soft_text') : $r('app.color.text_muted'))
          if (device.isSelf === true) {
            Text($r('app.string.device_this'))
              .fontSize(11)
              .fontColor($r('app.color.text_secondary'))
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(8)
              .backgroundColor($r('app.color.surface_raised'))
              .border({ width: 1, color: $r('app.color.card_border') })
          }
        }
        .padding({ left: 10, right: 12, top: 5, bottom: 5 })
        .borderRadius(14)
        .backgroundColor(this.deviceShowsOnline(device) ? $r('app.color.brand_tint_bg') : $r('app.color.icon_bg'))
        .border({ width: 1, color: this.deviceShowsOnline(device) ? $r('app.color.brand_tint_border') : $r('app.color.card_border') })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ top: 12, bottom: 6 })
      .alignItems(HorizontalAlign.Center)

      Column() {
        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Text($r('app.string.detail_tailnet'))
              .fontSize(11.5)
              .letterSpacing(0.3)
              .fontColor($r('app.color.text_muted'))
            Text(device.ip)
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .letterSpacing(-0.2)
              .fontColor($r('app.color.brand_white'))
              .maxLines(1)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Row() {
            SymbolGlyph(this.copiedDeviceId === device.id ? $r('sys.symbol.checkmark') : $r('sys.symbol.plus_square_on_square'))
              .fontSize(16)
              .fontColor([this.copiedDeviceId === device.id ? $r('app.color.brand_on') : $r('app.color.brand_soft_text')])
          }
          .width(36)
          .height(36)
          .justifyContent(FlexAlign.Center)
          .borderRadius(10)
          .backgroundColor(this.copiedDeviceId === device.id ?
          $r('app.color.brand_signal') : $r('app.color.brand_tint_bg'))
          .border({
            width: 1,
            color: this.copiedDeviceId === device.id ?
            $r('app.color.brand_signal') : $r('app.color.brand_tint_border')
          })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.copyIp(device);
          })
          .accessibilityText(this.copiedDeviceId === device.id ?
            localized(this.getUIContext(), $r('app.string.detail_copy_ip_a11y_copied')) :
            localized(this.getUIContext(), $r('app.string.detail_copy_ip_a11y'), device.name, device.ip))
          .focusable(true)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 13, bottom: 13 })
        .alignItems(VerticalAlign.Center)

        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })

        DetailInfoRowView({ label: $r('app.string.detail_magicdns'), value: device.dnsName })

        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })

        DetailInfoRowView({ label: $r('app.string.detail_latency'), value: this.deviceLatencyText(device) })

        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })

        DetailInfoRowView({ label: $r('app.string.detail_last_seen'), value: device.lastSeen })

        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })

        DetailInfoRowView({ label: $r('app.string.detail_key_expiry'), value: device.keyExpiry })
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  DeviceDetailPage() {
    Scroll() {
      Column({ space: 16 }) {
        if (this.currentDevice() !== null) {
          this.DetailBody(this.currentDevice() as MeshDevice)
          if (!(this.currentDevice() as MeshDevice).online && (this.currentDevice() as MeshDevice).isSelf !== true) {
            Button($r('app.string.delete_device'), { type: ButtonType.Capsule })
              .width('100%')
              .height(46)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.danger'))
              .backgroundColor($r('app.color.surface_card'))
              .border({ width: 1, color: $r('app.color.hairline') })
              .onClick(() => {
                void this.confirmDeleteDevice(this.currentDevice() as MeshDevice);
              })
          }
        } else {
          Text($r('app.string.detail_unavailable'))
            .fontSize(14)
            .fontColor($r('app.color.text_muted'))
            .padding({ top: 48 })
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .padding({ left: 16, right: 16, top: this.headerHeight() + 8, bottom: this.safeBottom + 24 })
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .align(Alignment.Top)
  }

  @Builder
  PageMap(name: string) {
    if (name === 'device') {
      NavDestination() {
        this.DeviceDetailPage()
      }
      .title({ builder: this.DetailTitle, height: this.headerHeight() }, this.titleOptions)
      .hideBackButton(true)
      .hideToolBar(true)
      .backgroundColor($r('app.color.app_background'))
      .onHidden(() => {
        this.detailOpen = false;
      })
    } else if (name === 'settings') {
      NavDestination() {
        SettingsPage({
          onOpenAbout: (): void => {
            this.openAbout();
          }
        })
      }
      .title({ builder: this.SettingsTitle, height: this.headerHeight() }, this.titleOptions)
      .hideBackButton(true)
      .hideToolBar(true)
      .backgroundColor($r('app.color.app_background'))
      .onHidden(() => {
        this.settingsOpen = false;
      })
    } else if (name === 'about') {
      NavDestination() {
        AboutPage()
      }
      .title({ builder: this.AboutTitle, height: this.headerHeight() }, this.titleOptions)
      .hideBackButton(true)
      .hideToolBar(true)
      .backgroundColor($r('app.color.app_background'))
      .onHidden(() => {
        this.aboutOpen = false;
      })
    }
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Navigation(this.navStack) {
        this.DevicesRoot()
      }
      .mode(NavigationMode.Stack)
      .title({ builder: this.RootTitle, height: this.headerHeight() }, this.titleOptions)
      .titleMode(NavigationTitleMode.Mini)
      .hideBackButton(true)
      .hideToolBar(true)
      .navDestination(this.PageMap)
      .width('100%')
      .height('100%')
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
      .backgroundColor(Color.Transparent)
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 180,
      colors: [[$r('app.color.app_background_top'), 0.0], [$r('app.color.app_background'), 1.0]]
    })
  }
}
