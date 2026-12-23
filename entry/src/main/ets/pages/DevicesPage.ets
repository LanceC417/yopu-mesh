import { pasteboard } from '@kit.BasicServicesKit';
import { uiMaterial } from '@kit.ArkUI';
import { showAppToast, showConfirmDialog } from '../common/Popup';
import { localized } from '../common/I18n';
import { PAGE_BOTTOM_GAP, PAGE_MAX_WIDTH, TITLE_ROW_HEIGHT } from '../common/Metrics';
import { controlButtonModifier, immersiveSupported, navigationTitleOptions } from '../common/Surface';
import {
  ConnectionState,
  DeviceKind,
  DevicePresence,
  initialSnapshot,
  LoginStage,
  MeshDevice,
  MeshSnapshot
} from '../engine/MeshTypes';
import { MeshStore } from '../engine/MeshStore';
import { PowerSwitch } from '../components/PowerSwitch';
import { AboutPage, SettingsPage } from './SettingsPage';

/** 对齐 Cadenza ActionMenuButton / cardMenuOptions：原生超薄菜单，不额外模拟材质。 */
function deviceMenuOptions(): MenuOptions {
  try {
    if (immersiveSupported()) {
      return {
        systemMaterial: new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.ULTRA_THIN })
      };
    }
  } catch (error) {
    // 系统材质不可用时保留原生菜单。
  }
  return {};
}

/** Cadenza 四点按钮同款超薄、交互光效、无额外阴影。 */
function deviceMenuControlMaterial(): SystemUiMaterial | undefined {
  try {
    if (immersiveSupported()) {
      return new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.ULTRA_THIN, interactive: true, lightEffect: {}, applyShadow: false
      });
    }
  } catch (error) {
    // 非 API26 设备仍可使用默认按钮。
  }
  return undefined;
}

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

/** 列表行数据模型：以稳定设备 ID 复用行组件，字段变化通过 @ObjectLink 原位刷新。 */
@Observed
class DeviceRowModel {
  id: string = '';
  name: string = '';
  kind: DeviceKind = DeviceKind.Computer;
  ip: string = '';
  presence: DevicePresence = DevicePresence.Unknown;
  fromCache: boolean = false;
  latencyMs: number = -1;
  isSelf: boolean = false;
  isFirst: boolean = false;
  isLast: boolean = false;
  operation: string = '';
}

/** 设备列表行：仅依赖 @ObjectLink 模型，排序/改名/换 IP/延迟变化时原位刷新而不是整行重建。 */
@Component
struct DeviceRowView {
  @ObjectLink model: DeviceRowModel;
  onOpen: (deviceId: string) => void = () => {};

  private icon(kind: DeviceKind): Resource {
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

  private isOnline(): boolean {
    return this.model.presence === DevicePresence.Online;
  }

  private statusText(): Resource {
    if (this.model.operation === 'delete') {
      return $r('app.string.device_deleting');
    }
    if (this.model.operation === 'rename') {
      return $r('app.string.device_renaming');
    }
    if (this.model.presence === DevicePresence.Online) {
      return $r('app.string.device_online');
    }
    if (this.model.presence === DevicePresence.Offline) {
      return $r('app.string.device_offline');
    }
    return $r('app.string.device_unknown');
  }

  private latencyText(): string {
    if (this.model.presence !== DevicePresence.Online || this.model.latencyMs < 0) {
      return '—';
    }
    return this.model.latencyMs + ' ms';
  }

  private a11y(): string {
    const ui = this.getUIContext();
    if (this.model.presence === DevicePresence.Online) {
      if (this.model.latencyMs >= 0) {
        return localized(ui, $r('app.string.devices_a11y_online'), this.model.name, this.model.latencyMs, this.model.ip);
      }
      return localized(ui, $r('app.string.devices_a11y_online_simple'), this.model.name, this.model.ip);
    }
    if (this.model.presence === DevicePresence.Unknown) {
      return localized(ui, $r('app.string.devices_a11y_unknown'), this.model.name, this.model.ip);
    }
    return localized(ui, $r('app.string.devices_a11y_offline'), this.model.name, this.model.ip);
  }

  build() {
    Column() {
      Column() {
        Row({ space: 10 }) {
          Row() {
            SymbolGlyph(this.icon(this.model.kind))
              .fontSize(17)
              .fontColor([this.isOnline() ? $r('app.color.text_primary') : $r('app.color.text_muted')])
          }
          .width(34)
          .height(34)
          .borderRadius(10)
          .backgroundColor($r('app.color.icon_bg'))
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)

          Column({ space: 2 }) {
            Row({ space: 6 }) {
              Text(this.model.name)
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.isOnline() ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
              if (this.model.isSelf) {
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
            Text(this.model.ip)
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
                .backgroundColor(this.isOnline() ? $r('app.color.brand_signal') : $r('app.color.dot_offline'))
              Text(this.statusText())
                .fontSize(11)
                .fontColor(this.isOnline() ? $r('app.color.brand_soft_text') : $r('app.color.text_muted'))
            }
            .alignItems(VerticalAlign.Center)
            Text(this.latencyText())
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
          this.onOpen(this.model.id);
        })
        .accessibilityGroup(true)
        .accessibilityText(this.a11y())
        .accessibilityDescription($r('app.string.devices_a11y_hint'))
        .focusable(true)

        if (!this.model.isLast) {
          Divider()
            .color($r('app.color.hairline'))
            .strokeWidth(1)
            .margin({ left: 56, right: 12 })
        }
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius({
        topLeft: this.model.isFirst ? 16 : 0,
        topRight: this.model.isFirst ? 16 : 0,
        bottomLeft: this.model.isLast ? 16 : 0,
        bottomRight: this.model.isLast ? 16 : 0
      })
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16 })
  }
}

/** 主界面「设备」：固定透光顶栏（Logo + Tailscale 账号提示与账号名 + 设置入口）、连接状态卡（含连接开关）、设备列表与详情/设置/关于导航栈。 */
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
  @State rowModels: DeviceRowModel[] = [];
  @State managementOperation: string = '';
  @State renameEditing: boolean = false;
  @State renameInput: string = '';
  private renameGuard: string = '';
  private renameStableId: string = '';
  private readonly store: MeshStore = MeshStore.getInstance();
  private readonly navStack: NavPathStack = new NavPathStack();
  private readonly titleOptions: NavigationTitleOptions = navigationTitleOptions();
  private readonly onSnapshot: (snapshot: MeshSnapshot) => void = (snapshot: MeshSnapshot): void => {
    this.snapshot = snapshot;
    this.syncRowModels(snapshot.devices);
  };
  private readonly detailMenuOptions: MenuOptions = deviceMenuOptions();
  private readonly detailMenuMaterial: SystemUiMaterial | undefined = deviceMenuControlMaterial();
  private pageGeneration: number = 0;
  private pageActive: boolean = false;
  private deleteOpSeq: number = 0;

  aboutToAppear(): void {
    this.pageGeneration++;
    this.pageActive = true;
    this.snapshot = this.store.getSnapshot();
    this.syncRowModels(this.snapshot.devices);
    this.store.subscribe(this.onSnapshot);
  }

  private isPageCurrent(generation: number): boolean {
    return this.pageActive && this.pageGeneration === generation;
  }

  private currentDeviceById(deviceId: string): MeshDevice | null {
    const list = this.snapshot.devices;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === deviceId) {
        return list[i];
      }
    }
    return null;
  }

  private syncRowModels(devices: MeshDevice[]): void {
    const selected = this.currentDevice();
    this.managementOperation = selected === null ? '' : this.store.deviceOperation(selected.stableId);
    if (devices.length === 0) {
      if (this.rowModels.length !== 0) {
        this.rowModels = [];
      }
      return;
    }
    const existing: Map<string, DeviceRowModel> = new Map();
    for (let i = 0; i < this.rowModels.length; i++) {
      existing.set(this.rowModels[i].id, this.rowModels[i]);
    }
    const next: DeviceRowModel[] = [];
    for (let i = 0; i < devices.length; i++) {
      const d = devices[i];
      let model = existing.get(d.id);
      if (model === undefined) {
        model = new DeviceRowModel();
        model.id = d.id;
      }
      model.name = d.name;
      model.kind = d.kind;
      model.ip = d.ip;
      model.presence = d.presence;
      model.fromCache = d.fromCache;
      model.latencyMs = d.latencyMs;
      model.isSelf = d.isSelf === true;
      model.isFirst = i === 0;
      model.isLast = i === devices.length - 1;
      model.operation = this.store.deviceOperation(d.stableId);
      next.push(model);
    }
    this.rowModels = next;
  }

  aboutToDisappear(): void {
    this.pageActive = false;
    this.pageGeneration++;
    this.deleteOpSeq++;
    this.store.unsubscribe(this.onSnapshot);
  }

  private onTogglePower(): void {
    if (this.snapshot.connection === ConnectionState.Connected) {
      this.store.setConnected(false);
    } else if (this.snapshot.connection === ConnectionState.Connecting) {
      this.store.cancelConnect();
    } else if (this.snapshot.connection === ConnectionState.Disconnecting) {
      // 断开清理失败时再次点按重试断开（不会新建连接）。
      this.store.setConnected(false);
    } else {
      this.store.setConnected(true);
    }
  }

  private stateLabel(state: ConnectionState): Resource {
    if (state === ConnectionState.Connected) {
      return $r('app.string.state_connected');
    }
    if (state === ConnectionState.Connecting) {
      return $r('app.string.state_connecting');
    }
    if (state === ConnectionState.Disconnecting) {
      return $r('app.string.state_disconnecting');
    }
    return $r('app.string.state_disconnected');
  }

  private stateDetail(state: ConnectionState): Resource {
    if (state === ConnectionState.Connected) {
      if (this.snapshot.connectionStale) {
        return $r('app.string.state_connected_stale_detail');
      }
      return $r('app.string.state_connected_detail');
    }
    if (state === ConnectionState.Connecting) {
      if (this.snapshot.connectionCached) {
        return $r('app.string.state_connecting_confirming');
      }
      return $r('app.string.state_connecting_detail');
    }
    if (state === ConnectionState.Disconnecting) {
      return $r('app.string.state_disconnecting_detail');
    }
    return $r('app.string.state_disconnected_detail');
  }

  private stateErrorText(): string {
    const code = this.snapshot.connectionError;
    if (code.length === 0) {
      return '';
    }
    let res: Resource = $r('app.string.connection_error_unknown');
    if (code === 'network') {
      res = $r('app.string.connection_error_network');
    } else if (code === 'timeout') {
      res = $r('app.string.connection_error_timeout');
    } else if (code === 'vpn_denied') {
      res = $r('app.string.connection_error_vpn_denied');
    } else if (code === 'vpn_occupied') {
      res = $r('app.string.connection_error_vpn_occupied');
    } else if (code === 'vpn_failed') {
      res = $r('app.string.connection_error_vpn_failed');
    } else if (code === 'disconnect_failed') {
      res = $r('app.string.connection_error_disconnect_failed');
    } else if (code === 'core_lost') {
      res = $r('app.string.connection_error_core_lost');
    } else if (code === 'signout_failed') {
      res = $r('app.string.connection_error_signout_failed');
    } else if (code === 'address') {
      res = $r('app.string.connection_error_address');
    }
    return localized(this.getUIContext(), res);
  }

  private stateTitleColor(state: ConnectionState): ResourceColor {
    if (state === ConnectionState.Connected) {
      return $r('app.color.brand_white');
    }
    if (state === ConnectionState.Connecting ||
      state === ConnectionState.Disconnecting) {
      return $r('app.color.state_connecting_title');
    }
    return $r('app.color.text_secondary');
  }

  private stateDotColor(state: ConnectionState): ResourceColor {
    if (state === ConnectionState.Connected) {
      return $r('app.color.brand_signal');
    }
    if (state === ConnectionState.Connecting ||
      state === ConnectionState.Disconnecting) {
      return $r('app.color.state_connecting_dot');
    }
    return $r('app.color.dot_offline');
  }

  private stateBorderColor(state: ConnectionState): ResourceColor {
    if (state === ConnectionState.Connected) {
      return $r('app.color.state_connected_border');
    }
    if (state === ConnectionState.Connecting ||
      state === ConnectionState.Disconnecting) {
      return $r('app.color.state_connecting_border');
    }
    return $r('app.color.state_offline_border');
  }

  private stateGradient(state: ConnectionState): Array<[ResourceColor, number]> {
    if (state === ConnectionState.Connected) {
      return [[$r('app.color.state_grad_connected'), 0.0], [$r('app.color.state_grad_end'), 1.0]];
    }
    if (state === ConnectionState.Connecting ||
      state === ConnectionState.Disconnecting) {
      return [[$r('app.color.state_grad_connecting'), 0.0], [$r('app.color.state_grad_end'), 1.0]];
    }
    return [[$r('app.color.state_grad_offline'), 0.0], [$r('app.color.state_grad_end'), 1.0]];
  }

  private onlineCount(): number {
    let count = 0;
    const devices = this.snapshot.devices;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].presence === DevicePresence.Online) {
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
    if (device.presence === DevicePresence.Online) {
      return $r('app.string.device_online');
    }
    if (device.presence === DevicePresence.Offline) {
      return $r('app.string.device_offline');
    }
    return $r('app.string.device_unknown');
  }

  private deviceShowsOnline(device: MeshDevice): boolean {
    return device.presence === DevicePresence.Online;
  }

  private deviceLatencyText(device: MeshDevice): string {
    if (device.presence !== DevicePresence.Online || device.latencyMs < 0) {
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
    if (device.isSelf === true || this.managementOperation.length > 0) {
      return;
    }
    if (!this.store.canDeleteDevice(device)) {
      showAppToast(ui, $r('app.string.toast_delete_stale'));
      return;
    }
    const pageGen = this.pageGeneration;
    const opSeq = ++this.deleteOpSeq;
    const guardToken = this.store.deleteGuardToken();
    const stableId = device.stableId;
    const confirmed = await showConfirmDialog(ui, {
      title: $r('app.string.delete_device_title'),
      message: $r('app.string.delete_device_message_named', device.name, device.ip),
      cancelText: $r('app.string.common_cancel'),
      confirmText: $r('app.string.delete_device'),
      confirmColor: $r('app.color.danger')
    });
    if (!confirmed || !this.isPageCurrent(pageGen) || opSeq !== this.deleteOpSeq) {
      return;
    }
    // 确认后复核页面、操作代次与账号/网络/会话/凭据上下文；目标必须仍是同一稳定 ID 且可删除。
    const currentTarget = this.currentDeviceById(device.id);
    if (this.store.deleteGuardToken() !== guardToken || currentTarget === null ||
      currentTarget.stableId !== stableId || !this.store.canDeleteDevice(currentTarget)) {
      showAppToast(ui, $r('app.string.toast_delete_stale'));
      return;
    }
    const result = await this.store.deleteDevice(device.id);
    if (!this.isPageCurrent(pageGen) || opSeq !== this.deleteOpSeq ||
      this.store.deleteGuardToken() !== guardToken) {
      return;
    }
    if (this.snapshot.loginStage !== LoginStage.SignedIn) {
      return;
    }
    if (result === 'ok') {
      showAppToast(ui, $r('app.string.toast_device_deleted'));
      if (this.detailOpen && this.selectedDeviceId === device.id) {
        this.navStack.pop();
      }
      return;
    }
    let res: Resource = $r('app.string.toast_delete_failed');
    if (result === 'no_credentials') {
      res = $r('app.string.toast_api_not_configured');
    } else if (result === 'binding_required') {
      res = $r('app.string.toast_delete_binding_required');
    } else if (result === 'unauthorized' || result === 'forbidden') {
      res = $r('app.string.toast_delete_unauthorized');
    } else if (result === 'network') {
      res = $r('app.string.toast_delete_network');
    } else if (result === 'stale') {
      res = $r('app.string.toast_delete_stale');
    } else if (result === 'cached') {
      res = $r('app.string.toast_delete_cached');
    } else if (result === 'unknown') {
      res = $r('app.string.toast_delete_unknown');
    } else if (result === 'online') {
      res = $r('app.string.toast_delete_online');
    } else if (result === 'busy') {
      res = $r('app.string.toast_delete_busy');
    } else if (result === 'still_exists') {
      res = $r('app.string.toast_delete_still_exists');
    } else if (result === 'unknown_result') {
      res = $r('app.string.toast_delete_unknown_result');
    } else if (result === 'self') {
      res = $r('app.string.toast_delete_self');
    } else if (result === 'session') {
      res = $r('app.string.toast_delete_session');
    }
    showAppToast(ui, res);
  }

  private startRename(device: MeshDevice): void {
    if (!this.store.canRenameDevice(device) || this.managementOperation.length > 0) {
      return;
    }
    this.renameInput = device.dnsName !== '—' ? device.dnsName.split('.')[0] : device.name;
    this.renameGuard = this.store.deleteGuardToken();
    this.renameStableId = device.stableId;
    this.renameEditing = true;
  }

  private async saveRename(device: MeshDevice): Promise<void> {
    if (!this.renameEditing || this.managementOperation.length > 0) {
      return;
    }
    const ui = this.getUIContext();
    const generation = this.pageGeneration;
    const seq = ++this.deleteOpSeq;
    if (this.renameGuard !== this.store.deleteGuardToken() || this.renameStableId !== device.stableId ||
      !this.store.canRenameDevice(device)) {
      this.renameEditing = false;
      showAppToast(ui, $r('app.string.toast_delete_stale'));
      return;
    }
    const guard = this.renameGuard;
    const result = await this.store.renameDevice(device.id, this.renameInput);
    if (!this.isPageCurrent(generation) || seq !== this.deleteOpSeq || guard !== this.store.deleteGuardToken()) {
      return;
    }
    if (result === 'ok' || result === 'sync_pending') {
      this.renameEditing = false;
      showAppToast(ui, result === 'ok' ? $r('app.string.toast_device_renamed') :
        $r('app.string.toast_rename_sync_pending'));
      return;
    }
    if (result === 'invalid_name') {
      showAppToast(ui, $r('app.string.toast_rename_invalid'));
    } else if (result === 'unauthorized' || result === 'forbidden') {
      showAppToast(ui, $r('app.string.toast_delete_unauthorized'));
    } else if (result === 'unknown_result') {
      showAppToast(ui, $r('app.string.toast_rename_unknown'));
    } else if (result === 'stale' || result === 'not_found') {
      showAppToast(ui, $r('app.string.toast_delete_stale'));
    } else {
      showAppToast(ui, $r('app.string.toast_rename_failed'));
    }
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

  private deviceA11y(device: MeshDevice): string {
    const ui = this.getUIContext();
    if (device.presence === DevicePresence.Online) {
      if (device.latencyMs >= 0) {
        return localized(ui, $r('app.string.devices_a11y_online'), device.name, device.latencyMs, device.ip);
      }
      return localized(ui, $r('app.string.devices_a11y_online_simple'), device.name, device.ip);
    }
    if (device.presence === DevicePresence.Unknown) {
      return localized(ui, $r('app.string.devices_a11y_unknown'), device.name, device.ip);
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
    this.renameEditing = false;
    this.managementOperation = this.store.deviceOperation(device.stableId);
    this.detailOpen = true;
    this.navStack.pushPathByName('device', '');
  }

  private openDeviceById(deviceId: string): void {
    const devices = this.snapshot.devices;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].id === deviceId) {
        this.openDevice(devices[i]);
        return;
      }
    }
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

  private copyDeviceAddress(dns: boolean): void {
    const device = this.currentDevice();
    if (device === null) {
      return;
    }
    const value = dns ? device.dnsName : device.ip;
    if (value.length === 0 || value === '—') {
      return;
    }
    const ui = this.getUIContext();
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        showAppToast(ui, $r('app.string.toast_copied_ip', value));
      }).catch(() => {
        showAppToast(ui, $r('app.string.toast_copy_failed'));
      });
    } catch (error) {
      showAppToast(ui, $r('app.string.toast_copy_failed'));
    }
  }

  private hasDeviceDns(): boolean {
    const device = this.currentDevice();
    return device !== null && device.dnsName.length > 0 && device.dnsName !== '—';
  }

  @Builder
  DeviceActionMenu() {
    Menu() {
      MenuItem({ content: $r('app.string.detail_copy_ip') })
        .contentFontColor($r('app.color.text_primary'))
        .onClick(() => { this.copyDeviceAddress(false); })
      if (this.hasDeviceDns()) {
        MenuItem({ content: $r('app.string.detail_copy_dns') })
          .contentFontColor($r('app.color.text_primary'))
          .onClick(() => { this.copyDeviceAddress(true); })
      }
      if (this.currentDevice() !== null && this.managementOperation.length === 0 && !this.renameEditing) {
        if (this.store.canRenameDevice(this.currentDevice() as MeshDevice)) {
          MenuItem({ content: $r('app.string.rename_device') })
            .contentFontColor($r('app.color.text_primary'))
            .onClick(() => {
              const device = this.currentDevice();
              if (device !== null) {
                this.startRename(device);
              }
            })
        }
        if (this.snapshot.apiConfigured && this.store.canDeleteDevice(this.currentDevice() as MeshDevice)) {
          MenuItem({ content: $r('app.string.delete_device') })
            .contentFontColor($r('app.color.danger'))
            .onClick(() => {
              const device = this.currentDevice();
              if (device !== null && this.snapshot.apiConfigured) {
                void this.confirmDeleteDevice(device);
              }
            })
        }
      }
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
            .fontSize(10)
            .fontWeight(FontWeight.Medium)
            .letterSpacing(0.6)
            .fontColor($r('app.color.text_muted'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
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
    .height(TITLE_ROW_HEIGHT + this.safeTop)
    .padding({ left: 16, right: 10, top: this.safeTop })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  SettingsTitle() {
    Column() {
      Row() {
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
    .height(TITLE_ROW_HEIGHT)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  AboutTitle() {
    Column() {
      Row() {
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
    .height(TITLE_ROW_HEIGHT)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  /** NavDestination 原生右侧菜单槽位：标题区域的测量不会挤掉按钮。 */
  @Builder
  DeviceMoreButton() {
    Row() {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.dot_grid_2x2'))
          .fontSize(22)
          .fontColor([$r('app.color.text_primary')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(40)
      .height(40)
      .padding(0)
      .buttonStyle(ButtonStyleMode.NORMAL)
      .backgroundColor(this.detailMenuMaterial === undefined ? $r('app.color.icon_bg') : Color.Transparent)
      .systemMaterial(this.detailMenuMaterial)
      .bindMenu(this.DeviceActionMenu, this.detailMenuOptions)
      .accessibilityText($r('app.string.detail_more_actions'))
      .focusable(true)
    }
    .width(60)
    .height(TITLE_ROW_HEIGHT)
    .padding({ right: 20 })
    .justifyContent(FlexAlign.End)
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  StateSection(state: ConnectionState) {
    Column() {
      Row({ space: 8 }) {
        Column() {
          Row({ space: 9 }) {
            Row()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor(this.stateDotColor(state))
            Text(this.stateLabel(state))
              .fontSize(28)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.stateTitleColor(state))
          }
          .alignItems(VerticalAlign.Center)

          Text(this.stateDetail(state))
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('app.color.text_secondary'))
            .padding({ left: 17 })
            .margin({ top: 3 })
          if (this.stateErrorText().length > 0) {
            Text(this.stateErrorText())
              .fontSize(11.5)
              .lineHeight(17)
              .fontColor($r('app.color.danger'))
              .padding({ left: 17 })
              .margin({ top: 3 })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        PowerSwitch({
          connection: state,
          onToggle: (): void => {
            this.onTogglePower();
          }
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: 18, right: 12, top: 15, bottom: 17 })
      .borderRadius(18)
      .border({ width: 1, color: this.stateBorderColor(state) })
      .linearGradient({ angle: 135, colors: this.stateGradient(state) })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: TITLE_ROW_HEIGHT + this.safeTop + 8 })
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
          // 仅在状态切换时重建这一张卡，避免 ListItem 继续复用过渡态的渐变和开关。
          if (this.snapshot.connection === ConnectionState.Connected) {
            this.StateSection(ConnectionState.Connected)
          } else if (this.snapshot.connection === ConnectionState.Connecting) {
            this.StateSection(ConnectionState.Connecting)
          } else if (this.snapshot.connection === ConnectionState.Disconnecting) {
            this.StateSection(ConnectionState.Disconnecting)
          } else {
            this.StateSection(ConnectionState.Disconnected)
          }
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
          ForEach(this.rowModels, (model: DeviceRowModel) => {
            ListItem() {
              DeviceRowView({
                model: model,
                onOpen: (deviceId: string): void => {
                  this.openDeviceById(deviceId);
                }
              })
            }
          }, (model: DeviceRowModel): string => model.id)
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
          if (this.managementOperation.length > 0) {
            Row({ space: 8 }) {
              LoadingProgress()
                .width(20)
                .height(20)
                .color($r('app.color.brand_signal'))
              Text(this.managementOperation === 'delete' ? $r('app.string.device_deleting') :
                $r('app.string.device_renaming'))
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
            }
            .width('100%')
            .height(46)
            .justifyContent(FlexAlign.Center)
            .constraintSize({ maxWidth: 340 })
          } else if (this.renameEditing) {
            Column({ space: 12 }) {
              TextInput({ text: this.renameInput, placeholder: $r('app.string.rename_device') })
                .height(46)
                .fontSize(14)
                .padding(12)
                .borderRadius(12)
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_muted'))
                .backgroundColor($r('app.color.input_fill'))
                .maxLength(63)
                .onChange((value: string) => {
                  this.renameInput = value;
                })
              Text($r('app.string.rename_device_hint'))
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
              Row({ space: 12 }) {
                Button($r('app.string.common_cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                  .layoutWeight(1)
                  .height(46)
                  .fontSize(16)
                  .fontColor($r('app.color.text_primary'))
                  .onClick(() => { this.renameEditing = false; })
                Divider()
                  .vertical(true)
                  .height(20)
                  .color($r('app.color.hairline'))
                  .hitTestBehavior(HitTestMode.None)
                Button($r('app.string.common_confirm'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                  .layoutWeight(1)
                  .height(46)
                  .fontSize(16)
                  .fontColor($r('app.color.brand_soft_text'))
                  .onClick(() => { void this.saveRename(this.currentDevice() as MeshDevice); })
              }
            }
            .width('100%')
            .padding(14)
            .backgroundColor($r('app.color.surface_card'))
            .borderRadius(16)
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
      .padding({ left: 16, right: 16, top: TITLE_ROW_HEIGHT + 8, bottom: this.safeBottom + 24 })
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .align(Alignment.Top)
  }

  // 顶部避让由子页整体承担，原生返回键与标题同高，整个页面的背景仍延伸到状态栏。
  @Builder
  PageMap(name: string) {
    if (name === 'device') {
      NavDestination() {
        this.DeviceDetailPage()
      }
      .title($r('app.string.common_device_detail'), this.titleOptions)
      .menus(this.DeviceMoreButton)
      .hideToolBar(true)
      .safeAreaPadding({ top: this.safeTop })
      .backgroundColor($r('app.color.app_background'))
      .onHidden(() => {
        this.deleteOpSeq++;
        this.detailOpen = false;
        this.renameEditing = false;
      })
    } else if (name === 'settings') {
      NavDestination() {
        SettingsPage({
          onOpenAbout: (): void => {
            this.openAbout();
          }
        })
      }
      .title({ builder: this.SettingsTitle, height: TITLE_ROW_HEIGHT }, this.titleOptions)
      .hideToolBar(true)
      .safeAreaPadding({ top: this.safeTop })
      .backgroundColor($r('app.color.app_background'))
      .onHidden(() => {
        this.settingsOpen = false;
      })
    } else if (name === 'about') {
      NavDestination() {
        AboutPage()
      }
      .title({ builder: this.AboutTitle, height: TITLE_ROW_HEIGHT }, this.titleOptions)
      .hideToolBar(true)
      .safeAreaPadding({ top: this.safeTop })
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
      .title({ builder: this.RootTitle, height: TITLE_ROW_HEIGHT + this.safeTop }, this.titleOptions)
      .titleMode(NavigationTitleMode.Mini)
      .hideBackButton(true)
      .hideToolBar(true)
      .navDestination(this.PageMap)
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)
    }
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 180,
      colors: [[$r('app.color.app_background_top'), 0.0], [$r('app.color.app_background'), 1.0]]
    })
  }
}
