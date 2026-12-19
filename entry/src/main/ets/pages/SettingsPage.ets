import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { appVersionLabel, REPO_URL, UPSTREAM_URL } from '../common/AppInfo';
import {
  APPEARANCE_DARK,
  APPEARANCE_LIGHT,
  APPEARANCE_SYSTEM,
  LANGUAGE_EN,
  LANGUAGE_SYSTEM,
  LANGUAGE_ZH
} from '../common/Appearance';
import { localized } from '../common/I18n';
import { PAGE_BOTTOM_GAP, PAGE_MAX_WIDTH, TITLE_ROW_HEIGHT } from '../common/Metrics';
import { dialogMaterial, dialogWidth, showAppToast, showConfirmDialog, showInfoDialog } from '../common/Popup';
import { ConnectionState, initialSnapshot, LoginStage, MeshSnapshot } from '../engine/MeshTypes';
import { MeshStore } from '../engine/MeshStore';

interface ChoiceOption {
  value: string;
  label: Resource;
}

function appearanceOptions(): ChoiceOption[] {
  return [
    { value: APPEARANCE_SYSTEM, label: $r('app.string.theme_system') },
    { value: APPEARANCE_LIGHT, label: $r('app.string.theme_light') },
    { value: APPEARANCE_DARK, label: $r('app.string.theme_dark') }
  ];
}

function languageOptions(): ChoiceOption[] {
  return [
    { value: LANGUAGE_SYSTEM, label: $r('app.string.lang_system') },
    { value: LANGUAGE_ZH, label: $r('app.string.lang_zh') },
    { value: LANGUAGE_EN, label: $r('app.string.lang_en') }
  ];
}

/** 主题/语言选择行：对齐 YPlayer 的「文字 + 下三角」原生菜单触发，菜单里打勾选中，不使用胶囊下拉框。 */
@Component
struct MenuRow {
  label: Resource = $r('app.string.settings_theme_row');
  @Prop selectedValue: string = LANGUAGE_SYSTEM;
  @StorageProp('appLangCode') langCode: string = 'zh';
  options: ChoiceOption[] = [];
  onPick: (value: string) => void = () => {};

  private selectedLabel(): Resource {
    for (let i = 0; i < this.options.length; i++) {
      if (this.options[i].value === this.selectedValue) {
        return this.options[i].label;
      }
    }
    return $r('app.string.theme_system');
  }

  @Builder
  MenuContent() {
    Menu() {
      ForEach(this.options, (item: ChoiceOption) => {
        MenuItem({ content: item.label })
          .selected(item.value === this.selectedValue)
          .selectIcon(true)
          .onClick(() => {
            this.onPick(item.value);
          })
      }, (item: ChoiceOption): string => item.value)
    }
  }

  build() {
    Row() {
      Text(this.label)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
      Blank()
      Row({ space: 6 }) {
        Text(this.selectedLabel())
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand_soft_text'))
          .maxLines(1)
        SymbolGlyph($r('sys.symbol.arrowtriangle_down_fill'))
          .fontSize(8)
          .fontColor([$r('app.color.brand_soft_text')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .height(32)
      .padding({ left: 8, right: 8 })
      .bindMenu(this.MenuContent, { placement: Placement.Bottom })
      .accessibilityGroup(true)
      .accessibilityText(this.selectedLabel())
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
  }
}

/** 栏目小标题：用 @Prop 接收标题资源，切语言时随父组件刷新。 */
@Component
struct SectionTitleView {
  @Prop title: Resource = $r('app.string.settings_account');

  build() {
    Text(this.title)
      .fontSize(12)
      .fontWeight(FontWeight.Bold)
      .letterSpacing(0.3)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .padding({ left: 4 })
  }
}

/** 信息行：标签与值均为资源，语言切换时自动重新解析。 */
@Component
struct InfoCardRow {
  label: Resource = $r('app.string.settings_engine_status');
  @Prop value: Resource = $r('app.string.value_plain', 'tailscale-rs');

  build() {
    Row({ space: 12 }) {
      Text(this.label)
        .fontSize(14)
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

/** 设置页：账号、外观、语言、连接选项、引擎状态与关于入口；由统一导航栈压栈显示。 */
@Component
export struct SettingsPage {
  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;
  @State snapshot: MeshSnapshot = initialSnapshot();
  onOpenAbout: () => void = () => {};
  private readonly store: MeshStore = MeshStore.getInstance();
  private readonly onSnapshot: (snapshot: MeshSnapshot) => void = (snapshot: MeshSnapshot): void => {
    this.snapshot = snapshot;
  };
  private signOutBusy: boolean = false;
  @State avatarFailed: boolean = false;
  @State apiDialogOpen: boolean = false;
  @State apiClientIdInput: string = '';
  @State apiClientSecretInput: string = '';
  @State apiSubmitting: boolean = false;
  private apiDialogId: number = -1;
  private apiDialogGeneration: number = 0;

  aboutToAppear(): void {
    this.snapshot = this.store.getSnapshot();
    this.store.subscribe(this.onSnapshot);
  }

  aboutToDisappear(): void {
    this.store.unsubscribe(this.onSnapshot);
  }

  private headerHeight(): number {
    return this.safeTop + TITLE_ROW_HEIGHT;
  }

  private accountName(): string {
    const account = this.snapshot.account;
    if (account === null) {
      return localized(this.getUIContext(), $r('app.string.settings_not_signed_in'));
    }
    return account.displayName.trim().length > 0 ? account.displayName.trim() : account.loginName;
  }

  private accountInitial(): string {
    const name = this.accountName();
    return name.length > 0 ? name.substring(0, 1).toUpperCase() : 'Y';
  }

  private accountDetail(): string {
    const account = this.snapshot.account;
    if (account === null) {
      return '';
    }
    if (account.displayName.trim().length > 0 && account.loginName.trim().length > 0) {
      return account.loginName;
    }
    return localized(this.getUIContext(), $r('app.string.settings_account_tailscale_login'));
  }

  private avatarUrl(): string {
    const account = this.snapshot.account;
    return account !== null ? account.avatarUrl : '';
  }

  private async openApiDialog(): Promise<void> {
    if (this.apiDialogOpen) {
      return;
    }
    this.apiClientIdInput = '';
    this.apiClientSecretInput = '';
    this.apiSubmitting = false;
    this.apiDialogOpen = true;
    const generation = ++this.apiDialogGeneration;
    try {
      const options: promptAction.CustomDialogOptions = {
        builder: () => {
          this.ApiDialog();
        },
        alignment: DialogAlignment.Center,
        width: dialogWidth(this.getUIContext()),
        cornerRadius: 32,
        maskColor: '#66000000',
        isModal: true,
        autoCancel: false,
        showInSubWindow: false,
        keyboardAvoidMode: KeyboardAvoidMode.DEFAULT,
        onDidDisappear: () => {
          if (generation === this.apiDialogGeneration) {
            this.apiDialogOpen = false;
            this.apiDialogId = -1;
          }
        }
      };
      const material = dialogMaterial();
      if (material !== undefined) {
        options.systemMaterial = material;
      } else {
        options.backgroundColor = $r('app.color.dialog_surface');
        options.backgroundBlurStyle = BlurStyle.NONE;
      }
      const id = await this.getUIContext().getPromptAction().openCustomDialog(options);
      if (generation === this.apiDialogGeneration && this.apiDialogOpen) {
        this.apiDialogId = id;
      } else {
        try {
          this.getUIContext().getPromptAction().closeCustomDialog(id);
        } catch (error) {
          // 弹窗已关闭。
        }
      }
    } catch (error) {
      this.apiDialogOpen = false;
      this.apiDialogId = -1;
    }
  }

  private closeApiDialog(): void {
    this.apiDialogGeneration++;
    const id = this.apiDialogId;
    this.apiDialogId = -1;
    this.apiDialogOpen = false;
    this.apiSubmitting = false;
    this.apiClientIdInput = '';
    this.apiClientSecretInput = '';
    if (id >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(id);
      } catch (error) {
        // 忽略重复关闭。
      }
    }
  }

  private async clearApiCredentials(): Promise<void> {
    const confirmed = await showConfirmDialog(this.getUIContext(), {
      title: $r('app.string.settings_api_clear_confirm_title'),
      message: $r('app.string.settings_api_clear_confirm_message'),
      cancelText: $r('app.string.common_cancel'),
      confirmText: $r('app.string.settings_api_clear'),
      confirmColor: $r('app.color.danger')
    });
    if (!confirmed) {
      return;
    }
    await this.store.clearApiCredentials();
    this.apiClientIdInput = '';
    this.apiClientSecretInput = '';
    this.closeApiDialog();
    showAppToast(this.getUIContext(), $r('app.string.toast_api_cleared'));
  }

  private async submitApiCredentials(): Promise<void> {
    if (this.apiSubmitting) {
      return;
    }
    const clientId = this.apiClientIdInput.trim();
    const secret = this.apiClientSecretInput.trim();
    if (clientId.length === 0 || secret.length === 0) {
      showAppToast(this.getUIContext(), $r('app.string.settings_api_incomplete'));
      return;
    }
    this.apiSubmitting = true;
    try {
      await this.store.setApiCredentials(clientId, secret);
      this.closeApiDialog();
      showAppToast(this.getUIContext(), $r('app.string.toast_api_saved'));
    } catch (error) {
      showAppToast(this.getUIContext(), $r('app.string.toast_api_save_failed'));
    } finally {
      this.apiSubmitting = false;
    }
  }

  private coreValue(): Resource {
    return $r('app.string.value_plain', this.snapshot.coreLabel);
  }

  private currentChoice(kind: string): string {
    return kind === 'appearance' ? this.snapshot.appearance : this.snapshot.language;
  }

  private async confirmBackupIdentity(): Promise<void> {
    const confirmed = await showConfirmDialog(this.getUIContext(), {
      title: $r('app.string.settings_identity_backup_confirm_title'),
      message: $r('app.string.settings_identity_backup_confirm_message'),
      cancelText: $r('app.string.common_cancel'),
      confirmText: $r('app.string.settings_identity_backup'),
      confirmColor: $r('app.color.brand_signal')
    });
    if (!confirmed) {
      return;
    }
    const ok = this.store.backupIdentity();
    showAppToast(this.getUIContext(), $r(ok ? 'app.string.toast_identity_backup_ok' : 'app.string.toast_identity_backup_fail'));
  }

  private async confirmRestoreIdentity(): Promise<void> {
    if (this.snapshot.connection !== ConnectionState.Disconnected) {
      showAppToast(this.getUIContext(), $r('app.string.toast_identity_restore_disconnect'));
      return;
    }
    const confirmed = await showConfirmDialog(this.getUIContext(), {
      title: $r('app.string.settings_identity_restore_confirm_title'),
      message: $r('app.string.settings_identity_restore_confirm_message'),
      cancelText: $r('app.string.common_cancel'),
      confirmText: $r('app.string.settings_identity_restore'),
      confirmColor: $r('app.color.danger')
    });
    if (!confirmed) {
      return;
    }
    const ok = await this.store.restoreIdentity();
    showAppToast(this.getUIContext(), $r(ok ? 'app.string.toast_identity_restore_ok' : 'app.string.toast_identity_restore_fail'));
  }

  private async confirmSignOut(): Promise<void> {
    if (this.signOutBusy) {
      return;
    }
    const confirmed = await showConfirmDialog(this.getUIContext(), {
      title: $r('app.string.settings_sign_out_title'),
      message: $r('app.string.settings_sign_out_message'),
      cancelText: $r('app.string.common_cancel'),
      confirmText: $r('app.string.settings_sign_out'),
      confirmColor: $r('app.color.danger')
    });
    if (!confirmed) {
      return;
    }
    this.signOutBusy = true;
    try {
      await this.store.signOut();
    } finally {
      this.signOutBusy = false;
    }
  }

  @Builder
  AccountSection() {
    Column({ space: 8 }) {
      SectionTitleView({ title: $r('app.string.settings_account') })
      Row({ space: 12 }) {
        Stack() {
          Text(this.accountInitial())
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          if (this.avatarUrl().length > 0 && !this.avatarFailed) {
            Image(this.avatarUrl())
              .width(42)
              .height(42)
              .borderRadius(21)
              .objectFit(ImageFit.Cover)
              .onError(() => {
                this.avatarFailed = true;
              })
          }
        }
        .width(42)
        .height(42)
        .borderRadius(21)
        .backgroundColor($r('app.color.surface_raised'))
        .border({ width: 1, color: $r('app.color.card_border') })
        .clip(true)
        .alignContent(Alignment.Center)

        Column({ space: 2 }) {
          Text(this.accountName())
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.accountDetail())
            .fontSize(12)
            .fontColor($r('app.color.text_muted'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_right_and_square'))
            .fontSize(19)
            .fontColor([$r('app.color.danger')])
        }
        .width(38)
        .height(38)
        .padding(0)
        .buttonStyle(ButtonStyleMode.NORMAL)
        .backgroundColor($r('app.color.surface_raised'))
        .border({ width: 1, color: $r('app.color.card_border') })
        .onClick(() => {
          void this.confirmSignOut();
        })
        .accessibilityText($r('app.string.settings_sign_out'))
        .focusable(true)
      }
      .width('100%')
      .padding({ left: 14, right: 12, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: this.headerHeight() + 8 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  ConnectionSection() {
    Column({ space: 8 }) {
      SectionTitleView({ title: $r('app.string.settings_connection') })
      Column() {
        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Text($r('app.string.settings_auto_reconnect'))
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
            Text($r('app.string.settings_auto_reconnect_desc'))
              .fontSize(12)
              .lineHeight(17)
              .fontColor($r('app.color.text_muted'))
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Toggle({ type: ToggleType.Switch, isOn: this.snapshot.autoReconnect })
            .selectedColor($r('app.color.brand_signal'))
            .switchPointColor($r('app.color.brand_on'))
            .onChange((isOn: boolean) => {
              if (isOn !== this.snapshot.autoReconnect) {
                this.store.setAutoReconnect(isOn);
              }
            })
            .accessibilityText($r('app.string.settings_auto_reconnect'))
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)

        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })

        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Text($r('app.string.settings_keep_alive'))
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
            Text($r('app.string.settings_keep_alive_desc'))
              .fontSize(12)
              .lineHeight(17)
              .fontColor($r('app.color.text_muted'))
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Toggle({ type: ToggleType.Switch, isOn: this.snapshot.backgroundKeepAlive })
            .selectedColor($r('app.color.brand_signal'))
            .switchPointColor($r('app.color.brand_on'))
            .onChange((isOn: boolean) => {
              if (isOn !== this.snapshot.backgroundKeepAlive) {
                this.store.setBackgroundKeepAlive(isOn);
              }
            })
            .accessibilityText($r('app.string.settings_keep_alive'))
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)

    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 20 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  EngineSection() {
    Column({ space: 8 }) {
      SectionTitleView({ title: $r('app.string.settings_engine') })
      Column() {
        InfoCardRow({
          label: $r('app.string.settings_engine_status'),
          value: this.snapshot.loginStage === LoginStage.SignedIn ?
          $r('app.string.settings_engine_running') : $r('app.string.settings_engine_stopped')
        })
        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })
        InfoCardRow({
          label: $r('app.string.settings_core_component'),
          value: this.coreValue()
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 20 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  DeviceAdminSection() {
    Column({ space: 8 }) {
      SectionTitleView({ title: $r('app.string.settings_device_admin') })
      Column() {
        Row({ space: 12 }) {
          Text($r('app.string.settings_api_credentials'))
            .fontSize(15)
            .fontColor($r('app.color.text_primary'))
          Blank()
          Text(this.snapshot.apiConfigured ? $r('app.string.settings_api_configured') :
          $r('app.string.settings_api_unconfigured'))
            .fontSize(13)
            .fontColor(this.snapshot.apiConfigured ? $r('app.color.brand_soft_text') : $r('app.color.text_muted'))
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(15)
            .fontColor([$r('app.color.text_muted')])
        }
        .width('100%')
        .height(52)
        .padding({ left: 14, right: 12 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          void this.openApiDialog();
        })
        .accessibilityGroup(true)
        .accessibilityText($r('app.string.settings_api_credentials'))
        .focusable(true)
        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })
        Row({ space: 12 }) {
          Text($r('app.string.settings_identity_backup'))
            .fontSize(15)
            .fontColor($r('app.color.text_primary'))
          Blank()
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(15)
            .fontColor([$r('app.color.text_muted')])
        }
        .width('100%')
        .height(52)
        .padding({ left: 14, right: 12 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          void this.confirmBackupIdentity();
        })
        .accessibilityGroup(true)
        .accessibilityText($r('app.string.settings_identity_backup'))
        .focusable(true)
        Divider()
          .color($r('app.color.hairline'))
          .margin({ left: 14, right: 14 })
        Row({ space: 12 }) {
          Text($r('app.string.settings_identity_restore'))
            .fontSize(15)
            .fontColor($r('app.color.text_primary'))
          Blank()
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(15)
            .fontColor([$r('app.color.text_muted')])
        }
        .width('100%')
        .height(52)
        .padding({ left: 14, right: 12 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          void this.confirmRestoreIdentity();
        })
        .accessibilityGroup(true)
        .accessibilityText($r('app.string.settings_identity_restore'))
        .focusable(true)
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 20 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  ApiDialog() {
    Scroll() {
      Column({ space: 14 }) {
        Column({ space: 8 }) {
          Text($r('app.string.settings_api_dialog_title'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text($r('app.string.settings_api_dialog_desc'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .fontSize(13)
            .lineHeight(19)
            .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')

        TextInput({ placeholder: $r('app.string.settings_api_client_id'), text: this.apiClientIdInput })
          .height(46)
          .fontSize(14)
          .padding(12)
          .borderRadius(12)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_muted'))
          .backgroundColor($r('app.color.input_fill'))
          .onChange((value: string) => {
            this.apiClientIdInput = value;
          })

        TextInput({ placeholder: $r('app.string.settings_api_client_secret'), text: this.apiClientSecretInput })
          .type(InputType.Password)
          .height(46)
          .fontSize(14)
          .padding(12)
          .borderRadius(12)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_muted'))
          .backgroundColor($r('app.color.input_fill'))
          .onChange((value: string) => {
            this.apiClientSecretInput = value;
          })

        if (this.snapshot.apiConfigured) {
          Button($r('app.string.settings_api_clear'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .height(40)
            .fontSize(14)
            .fontColor($r('app.color.danger'))
            .enabled(!this.apiSubmitting)
            .onClick(() => {
              void this.clearApiCredentials();
            })
        }

        Divider()
          .width('100%')
          .color($r('app.color.hairline'))

        Row({ space: 12 }) {
          Button($r('app.string.common_cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .layoutWeight(1)
            .height(46)
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .enabled(!this.apiSubmitting)
            .onClick(() => {
              this.closeApiDialog();
            })
          Divider()
            .vertical(true)
            .height(20)
            .color($r('app.color.hairline'))
            .hitTestBehavior(HitTestMode.None)
          Button($r('app.string.common_save'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .layoutWeight(1)
            .height(46)
            .fontSize(16)
            .fontColor($r('app.color.brand_soft_text'))
            .enabled(!this.apiSubmitting)
            .onClick(() => {
              void this.submitApiCredentials();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ top: 22, bottom: 18, left: 20, right: 20 })
    }
    .width('100%')
    .scrollBar(BarState.Auto)
  }

  @Builder
  AboutSection() {
    Column() {
      Column() {
        Row({ space: 12 }) {
          SymbolGlyph($r('sys.symbol.info_circle_fill'))
            .fontSize(20)
            .fontColor([$r('app.color.brand_signal')])
          Text($r('app.string.settings_about_entry'))
            .fontSize(15)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(15)
            .fontColor([$r('app.color.text_muted')])
        }
        .width('100%')
        .height(52)
        .padding({ left: 14, right: 12 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.onOpenAbout();
        })
        .accessibilityGroup(true)
        .accessibilityText($r('app.string.settings_about_entry'))
        .focusable(true)
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 20, bottom: 8 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  AppearanceCard() {
    Column({ space: 8 }) {
      SectionTitleView({ title: $r('app.string.settings_appearance') })
      Column() {
        MenuRow({
          label: $r('app.string.settings_theme_row'),
          selectedValue: this.currentChoice('appearance'),
          options: appearanceOptions(),
          onPick: (value: string): void => {
            this.store.setAppearance(value);
          }
        })
        MenuRow({
          label: $r('app.string.settings_language'),
          selectedValue: this.currentChoice('language'),
          options: languageOptions(),
          onPick: (value: string): void => {
            this.store.setLanguage(value);
          }
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 20 })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    List() {
      ListItem() {
        this.AccountSection()
      }
      ListItem() {
        this.AppearanceCard()
      }
      ListItem() {
        this.ConnectionSection()
      }
      ListItem() {
        this.EngineSection()
      }
      ListItem() {
        this.DeviceAdminSection()
      }
      ListItem() {
        this.AboutSection()
      }
    }
    .width('100%')
    .height('100%')
    .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
    .contentEndOffset(this.safeBottom + PAGE_BOTTOM_GAP)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }
}

/** 关于页：项目信息、链接与声明；由统一导航栈压栈显示。 */
@Component
export struct AboutPage {
  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;
  @StorageProp('appLangCode') appLangCode: string = 'zh';
  @State snapshot: MeshSnapshot = initialSnapshot();
  @State noticesBody: string = '';
  @State noticesOpen: boolean = false;
  private noticesDialogId: number = -1;
  private noticesGeneration: number = 0;
  private readonly store: MeshStore = MeshStore.getInstance();
  private readonly onSnapshot: (snapshot: MeshSnapshot) => void = (snapshot: MeshSnapshot): void => {
    this.snapshot = snapshot;
  };

  aboutToAppear(): void {
    this.snapshot = this.store.getSnapshot();
    this.store.subscribe(this.onSnapshot);
  }

  aboutToDisappear(): void {
    this.store.unsubscribe(this.onSnapshot);
  }

  private headerHeight(): number {
    return this.safeTop + TITLE_ROW_HEIGHT;
  }

  private coreValue(): Resource {
    return $r('app.string.value_plain', this.snapshot.coreLabel);
  }

  private linkA11y(label: Resource, hint: string): string {
    return localized(this.getUIContext(), label) + ' ' + hint;
  }

  private openExternal(url: string): void {
    const ui = this.getUIContext();
    try {
      const context = ui.getHostContext() as common.UIAbilityContext;
      context.openLink(url).catch((error: Error) => {
        console.warn('[About] openLink failed: ' + error.message);
        showAppToast(ui, $r('app.string.about_link_failed'));
      });
    } catch (error) {
      console.warn('[About] openLink failed: ' + (error as Error).message);
      showAppToast(ui, $r('app.string.about_link_failed'));
    }
  }

  @Builder
  LinkRow(label: Resource, hint: string, url: string) {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(label)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text(hint)
          .fontSize(12)
          .fontColor($r('app.color.text_muted'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(15)
        .fontColor([$r('app.color.text_muted')])
    }
    .width('100%')
    .padding({ left: 14, right: 12, top: 12, bottom: 12 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.openExternal(url);
    })
    .accessibilityGroup(true)
    .accessibilityText(label)
    .focusable(true)
  }

  private noticesText(): string {
    const ui = this.getUIContext();
    const parts: string[] = [
      localized(ui, $r('app.string.about_notice_1')),
      localized(ui, $r('app.string.about_notice_2')),
      localized(ui, $r('app.string.about_notice_3')),
      localized(ui, $r('app.string.about_notice_4'))
    ];
    const lines: string[] = [];
    for (let i = 0; i < parts.length; i++) {
      lines.push((i + 1) + '. ' + parts[i]);
    }
    return lines.join('\n\n');
  }

  private closeNotices(): void {
    this.noticesGeneration++;
    const id = this.noticesDialogId;
    this.noticesDialogId = -1;
    this.noticesOpen = false;
    if (id >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(id);
      } catch (error) {
        // 忽略重复关闭。
      }
    }
  }

  private async openNotices(): Promise<void> {
    if (this.noticesOpen) {
      return;
    }
    this.noticesBody = this.noticesText();
    this.noticesOpen = true;
    const generation = ++this.noticesGeneration;
    try {
      const options: promptAction.CustomDialogOptions = {
        builder: () => {
          this.NoticesDialog();
        },
        alignment: DialogAlignment.Center,
        width: dialogWidth(this.getUIContext()),
        cornerRadius: 32,
        maskColor: '#66000000',
        isModal: true,
        autoCancel: true,
        showInSubWindow: false,
        onDidDisappear: () => {
          if (generation === this.noticesGeneration) {
            this.noticesOpen = false;
            this.noticesDialogId = -1;
          }
        }
      };
      const material = dialogMaterial();
      if (material !== undefined) {
        options.systemMaterial = material;
      } else {
        options.backgroundColor = $r('app.color.dialog_surface');
        options.backgroundBlurStyle = BlurStyle.NONE;
      }
      const id = await this.getUIContext().getPromptAction().openCustomDialog(options);
      if (generation === this.noticesGeneration && this.noticesOpen) {
        this.noticesDialogId = id;
      } else {
        try {
          this.getUIContext().getPromptAction().closeCustomDialog(id);
        } catch (error) {
          // 弹窗已关闭。
        }
      }
    } catch (error) {
      this.noticesOpen = false;
      this.noticesDialogId = -1;
    }
  }

  @Builder
  NoticesDialog() {
    Column({ space: 14 }) {
      Text($r('app.string.about_notices'))
        .width('100%')
        .textAlign(TextAlign.Center)
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))

      Scroll() {
        Text(this.noticesBody)
          .width('100%')
          .fontSize(14)
          .lineHeight(21)
          .fontColor($r('app.color.text_secondary'))
          .textAlign(TextAlign.Start)
      }
      .width('100%')
      .constraintSize({ maxHeight: 420 })
      .scrollBar(BarState.Auto)
      .align(Alignment.TopStart)

      Divider()
        .width('100%')
        .color($r('app.color.hairline'))

      Button($r('app.string.common_close'), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .width('100%')
        .height(46)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.brand_soft_text'))
        .onClick(() => {
          this.closeNotices();
        })
    }
    .width('100%')
    .padding({ top: 22, bottom: 18, left: 22, right: 22 })
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Column({ space: 8 }) {
          Image($r('app.media.startup_logo'))
            .width(112)
            .height(112)
            .objectFit(ImageFit.Contain)
            .interpolation(ImageInterpolation.High)
          Text($r('app.string.brand_name'))
            .fontSize(22)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.brand_white'))
            .textAlign(TextAlign.Center)
          Row({ space: 6 }) {
            Text($r('app.string.brand_en'))
              .fontSize(11)
              .letterSpacing(1.4)
              .fontColor($r('app.color.text_muted'))
            Text('·')
              .fontSize(11)
              .fontColor($r('app.color.text_muted'))
            Text(appVersionLabel(this.appLangCode))
              .fontSize(11)
              .letterSpacing(1.0)
              .fontColor($r('app.color.text_muted'))
          }
          .justifyContent(FlexAlign.Center)
        }
        .width('100%')
        .padding({ top: 10, bottom: 2 })
        .alignItems(HorizontalAlign.Center)

        Column() {
          InfoCardRow({ label: $r('app.string.about_project'), value: $r('app.string.about_project_value') })
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          InfoCardRow({ label: $r('app.string.settings_core_component'), value: this.coreValue() })
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          InfoCardRow({ label: $r('app.string.about_stack'), value: $r('app.string.value_plain', 'ArkTS · ArkUI · Rust') })
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          InfoCardRow({ label: $r('app.string.about_version'), value: $r('app.string.value_plain', appVersionLabel(this.appLangCode)) })
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          InfoCardRow({ label: $r('app.string.about_author'), value: $r('app.string.value_plain', 'Lance') })
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          InfoCardRow({ label: $r('app.string.about_license'), value: $r('app.string.value_plain', 'BSD-3-Clause') })
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          Row({ space: 12 }) {
            Text($r('app.string.about_notices'))
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Blank()
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('app.color.text_muted')])
          }
          .width('100%')
          .height(52)
          .padding({ left: 14, right: 14 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.openNotices();
          })
          .accessibilityGroup(true)
          .accessibilityText($r('app.string.about_notices'))
          .focusable(true)
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(16)
        .clip(true)

        Column() {
          this.LinkRow($r('app.string.about_source'), 'github.com/LanceC417/yopu-mesh', REPO_URL)
          Divider()
            .color($r('app.color.hairline'))
            .margin({ left: 14, right: 14 })
          this.LinkRow($r('app.string.about_upstream'), 'github.com/tailscale/tailscale-rs', UPSTREAM_URL)
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(16)
        .clip(true)

      }
      .width('100%')
      .constraintSize({ maxWidth: PAGE_MAX_WIDTH })
      .padding({ left: 16, right: 16, top: this.headerHeight() + 8, bottom: this.safeBottom + 24 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .align(Alignment.Top)
  }
}
