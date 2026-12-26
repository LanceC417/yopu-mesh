import { PrivacyPolicyLink } from '../components/PrivacyPolicyView';
import { common } from '@kit.AbilityKit';
import { promptAction, window } from '@kit.ArkUI';
import { showAppToast, dialogMaterial, showConfirmDialog } from '../common/Popup';
import { localized } from '../common/I18n';
import { parseAuthUrl } from '../common/AuthUrl';
import { initialSnapshot, LoginStage, MeshSnapshot } from '../engine/MeshTypes';
import { MeshStore } from '../engine/MeshStore';

/** 登录页：浏览器授权（系统浏览器打开官方页面）或 auth key 两种入口。 */
@Component
export struct LoginPage {
  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;
  @State snapshot: MeshSnapshot = initialSnapshot();
  @State keyValue: string = '';
  @State keyError: string = '';
  @State keySubmitting: boolean = false;
  private readonly store: MeshStore = MeshStore.getInstance();
  private readonly onSnapshot: (snapshot: MeshSnapshot) => void = (snapshot: MeshSnapshot): void => {
    this.snapshot = snapshot;
  };
  private dialogOpen: boolean = false;
  private dialogId: number = -1;
  private dialogGeneration: number = 0;
  private dialogWidthVp: number = 320;
  private disposed: boolean = false;
  @State resetBusy: boolean = false;
  private pageGeneration: number = 0;

  aboutToAppear(): void {
    this.pageGeneration++;
    this.disposed = false;
    this.snapshot = this.store.getSnapshot();
    this.store.subscribe(this.onSnapshot);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.pageGeneration++;
    this.store.unsubscribe(this.onSnapshot);
    this.closeAuthKeyDialog();
  }

  private isPageCurrent(generation: number): boolean {
    return !this.disposed && this.pageGeneration === generation;
  }

  private isAuthDialogCurrent(pageGeneration: number, dialogGeneration: number): boolean {
    return this.isPageCurrent(pageGeneration) && this.dialogOpen &&
      this.dialogGeneration === dialogGeneration;
  }

  private async editorWidth(): Promise<number> {
    const ui = this.getUIContext();
    try {
      const context = ui.getHostContext();
      if (context) {
        const host = await window.getLastWindow(context);
        const widthPx = host.getWindowProperties().windowRect.width;
        if (widthPx > 0) {
          return Math.min(480, Math.round(ui.px2vp(widthPx) * 0.88));
        }
      }
    } catch (error) {
      // 读取窗口宽度失败时使用默认宽度。
    }
    return Math.min(480, Math.round(ui.px2vp(360)));
  }

  private openAuthKeyDialog(): void {
    if (this.disposed || this.dialogOpen || this.snapshot.loginStage !== LoginStage.SignedOut) {
      return;
    }
    this.keyValue = '';
    this.keyError = '';
    this.keySubmitting = false;
    this.dialogOpen = true;
    const generation = ++this.dialogGeneration;
    void this.showAuthKeyDialog(generation);
  }

  private async showAuthKeyDialog(generation: number): Promise<void> {
    try {
      const widthVp = await this.editorWidth();
      if (generation !== this.dialogGeneration || !this.dialogOpen) {
        return;
      }
      this.dialogWidthVp = widthVp;
      const options: promptAction.CustomDialogOptions = {
        builder: () => {
          this.AuthKeyDialog();
        },
        alignment: DialogAlignment.Center,
        width: widthVp,
        cornerRadius: 32,
        maskColor: '#66000000',
        isModal: true,
        autoCancel: false,
        showInSubWindow: false,
        keyboardAvoidMode: KeyboardAvoidMode.DEFAULT,
        onDidDisappear: () => {
          if (generation === this.dialogGeneration) {
            // 弹窗被系统关闭或取消后清空敏感输入，并让在途提交失效。
            if (this.keySubmitting) {
              this.store.cancelAuthKeyLogin();
            }
            this.dialogGeneration++;
            this.dialogOpen = false;
            this.dialogId = -1;
            this.keyValue = '';
            this.keyError = '';
            this.keySubmitting = false;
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
      const id: number = await this.getUIContext().getPromptAction().openCustomDialog(options);
      if (generation === this.dialogGeneration && this.dialogOpen) {
        this.dialogId = id;
      } else {
        try {
          this.getUIContext().getPromptAction().closeCustomDialog(id);
        } catch (error) {
          // 弹窗已在关闭流程中。
        }
      }
    } catch (error) {
      console.error('[Login] open auth key dialog failed: ' + (error as Error).message);
      if (generation === this.dialogGeneration) {
        this.dialogGeneration++;
        this.dialogOpen = false;
        this.dialogId = -1;
        this.keyValue = '';
        this.keyError = '';
        this.keySubmitting = false;
        if (!this.disposed) {
          showAppToast(this.getUIContext(), $r('app.string.login_err_dialog'));
        }
      }
    }
  }

  private closeAuthKeyDialog(): void {
    if (this.keySubmitting) {
      this.store.cancelAuthKeyLogin();
    }
    this.dialogGeneration++;
    const id = this.dialogId;
    this.dialogId = -1;
    const wasOpen = this.dialogOpen;
    this.dialogOpen = false;
    this.keyValue = '';
    this.keyError = '';
    this.keySubmitting = false;
    if (id >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(id);
      } catch (error) {
        console.warn('[Login] close auth key dialog failed: ' + (error as Error).message);
      }
    } else if (wasOpen) {
      // 弹窗尚在创建中：generation 已变化，创建完成后会立即自关闭。
    }
  }

  private async submitAuthKey(): Promise<void> {
    if (this.keySubmitting || this.snapshot.cleanupPending) {
      return;
    }
    const ui = this.getUIContext();
    const trimmed = this.keyValue.trim();
    if (trimmed.length === 0) {
      this.keyError = localized(ui, $r('app.string.login_err_empty'));
      return;
    }
    if (!trimmed.startsWith('tskey-auth-')) {
      this.keyError = localized(ui, $r('app.string.login_err_format'));
      return;
    }
    const pageGen = this.pageGeneration;
    const dialogGen = this.dialogGeneration;
    this.keySubmitting = true;
    this.keyError = '';
    try {
      const outcome = await this.store.signInWithAuthKey(trimmed);
      if (!this.isAuthDialogCurrent(pageGen, dialogGen)) {
        return;
      }
      if (!outcome.ok) {
        let messageRes: Resource = $r('app.string.login_err_failed');
        if (outcome.message === 'empty') {
          messageRes = $r('app.string.login_err_empty');
        } else if (outcome.message === 'format') {
          messageRes = $r('app.string.login_err_format');
        } else if (outcome.message === 'rejected') {
          messageRes = $r('app.string.login_err_rejected');
        } else if (outcome.message === 'network') {
          messageRes = $r('app.string.login_err_network');
        } else if (outcome.message === 'timeout') {
          messageRes = $r('app.string.login_err_timeout');
        } else if (outcome.message === 'identity_store') {
          messageRes = $r('app.string.login_err_identity_store');
        } else if (outcome.message === 'cleanup_pending') {
          messageRes = $r('app.string.login_err_cleanup_pending');
        }
        this.keyError = localized(ui, messageRes);
        return;
      }
      this.closeAuthKeyDialog();
    } catch (error) {
      if (this.isAuthDialogCurrent(pageGen, dialogGen)) {
        this.keyError = localized(ui, $r('app.string.login_err_failed'));
      }
    } finally {
      if (this.isAuthDialogCurrent(pageGen, dialogGen)) {
        this.keySubmitting = false;
      }
    }
  }

  private async retryCleanup(): Promise<void> {
    const ui = this.getUIContext();
    const pageGen = this.pageGeneration;
    const ok = await this.store.retryPendingCleanup();
    if (!this.isPageCurrent(pageGen)) {
      return;
    }
    if (!ok) {
      showAppToast(ui, $r('app.string.login_err_cleanup_pending'));
    }
  }

  private authHost(): string {
    const parsed = parseAuthUrl(this.snapshot.authUrl);
    return parsed !== null ? parsed.host : '';
  }

  private loginErrorText(): string {
    const code = this.snapshot.loginError;
    if (code.length === 0) {
      return '';
    }
    const ui = this.getUIContext();
    if (code === 'session_expired') {
      return localized(ui, $r('app.string.login_err_session_expired'));
    }
    if (code === 'authkey_rejected') {
      return localized(ui, $r('app.string.login_err_rejected'));
    }
    if (code === 'network' || code === 'connection_reset') {
      return localized(ui, $r('app.string.login_err_network'));
    }
    if (code === 'timeout') {
      return localized(ui, $r('app.string.login_err_timeout'));
    }
    if (code === 'identity_store') {
      return localized(ui, $r('app.string.login_err_identity_store'));
    }
    if (code === 'cleanup_pending') {
      return localized(ui, $r('app.string.login_err_cleanup_pending'));
    }
    if (code === 'invalid_url') {
      return localized(ui, $r('app.string.login_err_invalid_url'));
    }
    if (code === 'open_link') {
      return localized(ui, $r('app.string.login_err_open_link'));
    }
    return localized(ui, $r('app.string.login_err_failed'));
  }

  private async confirmResetIdentity(): Promise<void> {
    if (this.resetBusy || this.dialogOpen || this.snapshot.loginStage !== LoginStage.SignedOut) return;
    const generation = this.pageGeneration;
    this.resetBusy = true;
    try {
      const confirmed = await showConfirmDialog(this.getUIContext(), {
        title: $r('app.string.settings_forget_identity_title'),
        message: $r('app.string.settings_forget_identity_message'),
        cancelText: $r('app.string.common_cancel'),
        confirmText: $r('app.string.settings_forget_identity'),
        confirmColor: $r('app.color.danger')
      });
      if (!confirmed || !this.isPageCurrent(generation)) return;
      const ok = await this.store.resetSignedOutIdentity();
      if (this.isPageCurrent(generation)) {
        showAppToast(this.getUIContext(), ok ? $r('app.string.toast_identity_reset_ok') : $r('app.string.toast_signout_cleanup_pending'));
      }
    } finally {
      if (this.isPageCurrent(generation)) this.resetBusy = false;
    }
  }

  @Builder
  AuthActions() {
    Column({ space: 12 }) {
      Text($r('app.string.login_subtitle'))
        .fontSize(12)
        .fontColor($r('app.color.text_muted'))
        .textAlign(TextAlign.Center)
        .margin({ bottom: 4 })
      if (this.snapshot.loginError.length > 0 && !this.snapshot.cleanupPending) {
        Text(this.loginErrorText())
          .fontSize(12.5)
          .fontColor($r('app.color.danger'))
          .textAlign(TextAlign.Center)
      }
      if (this.snapshot.cleanupPending) {
        Column({ space: 8 }) {
          Text($r('app.string.login_err_cleanup_pending'))
            .fontSize(12.5)
            .lineHeight(18)
            .fontColor($r('app.color.danger'))
            .textAlign(TextAlign.Center)
          Button($r('app.string.action_continue_cleanup'), { type: ButtonType.Capsule })
            .width('100%')
            .height(46)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.ghost_button_bg'))
            .border({ width: 1, color: $r('app.color.ghost_button_border') })
            .onClick(() => {
              void this.retryCleanup();
            })
        }
        .width('100%')
      } else {
        Button($r('app.string.login_browser'), { type: ButtonType.Capsule })
          .width('100%')
          .height(50)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand_on'))
          .backgroundColor($r('app.color.brand_signal'))
          .enabled(!this.resetBusy)
          .onClick(() => {
            this.store.startBrowserAuth();
          })
        Button($r('app.string.login_authkey'), { type: ButtonType.Capsule })
          .width('100%')
          .height(50)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.ghost_button_bg'))
          .border({ width: 1, color: $r('app.color.ghost_button_border') })
          .enabled(!this.resetBusy)
          .onClick(() => {
            this.openAuthKeyDialog();
          })
        Text($r('app.string.login_machine_identity_note'))
          .fontSize(12).fontColor($r('app.color.text_muted')).textAlign(TextAlign.Center)
        Button($r('app.string.settings_forget_identity'), { type: ButtonType.Normal })
          .fontSize(12).fontColor($r('app.color.text_muted')).backgroundColor(Color.Transparent)
          .height(40).enabled(!this.resetBusy)
          .onClick(() => { void this.confirmResetIdentity(); })
      }
    }
    .width('100%')
  }

  /** 授权域名与按钮使用同一校验结果，只展示官方 HTTPS 主机。 */
  private authDomain(): string {
    return this.authHost();
  }

  @Builder
  BrowserWaiting() {
    Column({ space: 10 }) {
      Row({ space: 9 }) {
        LoadingProgress()
          .width(22)
          .height(22)
          .color($r('app.color.brand_signal'))
        Text($r('app.string.login_waiting_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand_white'))
      }
      .alignItems(VerticalAlign.Center)

      Text($r('app.string.login_waiting_body'))
        .fontSize(12.5)
        .lineHeight(18)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)

      if (this.snapshot.loginError.length > 0) {
        Text(this.loginErrorText())
          .fontSize(12.5)
          .lineHeight(18)
          .fontColor($r('app.color.danger'))
          .textAlign(TextAlign.Center)
      }

      if (this.authDomain().length > 0) {
        Text($r('app.string.login_waiting_domain', this.authDomain()))
          .fontSize(11.5)
          .fontColor($r('app.color.brand_soft_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .borderRadius(10)
          .backgroundColor($r('app.color.brand_tint_bg'))
          .border({ width: 1, color: $r('app.color.brand_tint_border') })
      }

      Text($r('app.string.login_waiting_preview'))
        .fontSize(11)
        .lineHeight(16)
        .fontColor($r('app.color.text_muted'))
        .textAlign(TextAlign.Center)
        .margin({ top: 2 })

      if (this.authHost().length > 0) {
        Button($r('app.string.login_web_external'), { type: ButtonType.Capsule })
          .width('100%')
          .height(44)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand_on'))
          .backgroundColor($r('app.color.brand_signal'))
          .onClick(() => {
            void this.store.openAuthExternally();
          })
      }

      Button($r('app.string.common_cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .height(44)
        .fontSize(14)
        .fontColor($r('app.color.text_primary'))
        .onClick(() => {
          this.store.cancelBrowserAuth();
        })
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 16, bottom: 12 })
    .alignItems(HorizontalAlign.Center)
    .borderRadius(20)
    .border({ width: 1, color: $r('app.color.state_connected_border') })
    .linearGradient({
      angle: 135,
      colors: [[$r('app.color.state_grad_connected'), 0.0], [$r('app.color.state_grad_end'), 1.0]]
    })
  }

  @Builder
  AuthKeyDialog() {
    Scroll() {
      Column({ space: 14 }) {
        Column({ space: 8 }) {
          Text($r('app.string.login_authkey'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text($r('app.string.login_authkey_desc'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .fontSize(14)
            .lineHeight(20)
            .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')

        TextInput({ placeholder: 'tskey-auth-…', text: this.keyValue })
          .type(InputType.Password)
          .maxLength(256)
          .enterKeyType(EnterKeyType.Done)
          .height(48)
          .fontSize(15)
          .padding(12)
          .borderRadius(12)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_muted'))
          .backgroundColor($r('app.color.input_fill'))
          .onChange((value: string) => {
            this.keyValue = value;
            if (this.keyError !== '') {
              this.keyError = '';
            }
          })
          .onSubmit(() => {
            void this.submitAuthKey();
          })

        if (this.keyError !== '') {
          Text(this.keyError)
            .width('100%')
            .textAlign(TextAlign.Center)
            .fontSize(12.5)
            .fontColor($r('app.color.danger'))
        }

        Text($r('app.string.login_authkey_preview'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .fontSize(11.5)
          .lineHeight(17)
          .fontColor($r('app.color.text_muted'))

        Divider()
          .width('100%')
          .color($r('app.color.hairline'))

        Row({ space: 12 }) {
          Button($r('app.string.common_cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .layoutWeight(1)
            .height(48)
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .enabled(!this.keySubmitting)
            .onClick(() => {
              this.closeAuthKeyDialog();
            })
          Divider()
            .vertical(true)
            .height(20)
            .color($r('app.color.hairline'))
            .hitTestBehavior(HitTestMode.None)
          Button(this.keySubmitting ? $r('app.string.common_signing_in') : $r('app.string.common_login'),
            { buttonStyle: ButtonStyleMode.TEXTUAL })
            .layoutWeight(1)
            .height(48)
            .fontSize(16)
            .fontColor($r('app.color.brand_soft_text'))
            .enabled(!this.keySubmitting)
            .onClick(() => {
              void this.submitAuthKey();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ top: 22, bottom: 20, left: 20, right: 20 })
    }
    .width(this.dialogWidthVp)
    .constraintSize({ maxWidth: 480 })
    .scrollBar(BarState.Auto)
  }

  @Builder
  LoginRoot() {
    Stack() {
      Column() {
        Column({ space: 0 }) {
          Image($r('app.media.startup_logo'))
            .width(176)
            .height(176)
            .objectFit(ImageFit.Contain)
            .interpolation(ImageInterpolation.High)
          Text($r('app.string.brand_name'))
            .fontSize(30)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.brand_white'))
            .letterSpacing(0.8)
            .textAlign(TextAlign.Center)
          Text($r('app.string.brand_en'))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand_soft_text'))
            .letterSpacing(3.2)
            .margin({ top: 10 })
          Text($r('app.string.tagline'))
            .fontSize(14)
            .fontColor($r('app.color.brand_body'))
            .letterSpacing(0.4)
            .textAlign(TextAlign.Center)
            .margin({ top: 18 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .padding({ top: this.safeTop + 24 })

        Column() {
          if (this.snapshot.loginStage === LoginStage.AwaitingBrowser) {
            this.BrowserWaiting()
          } else {
            this.AuthActions()
          }
        }
        .width('100%')

        Column({ space: 6 }) {
          PrivacyPolicyLink()
          Text($r('app.string.login_preview_footer'))
            .fontSize(11)
            .fontColor($r('app.color.brand_faint'))
            .textAlign(TextAlign.Center)
          Text($r('app.string.disclaimer'))
            .fontSize(11)
            .fontColor($r('app.color.brand_faint'))
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .margin({ top: 16 })
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 24, right: 24, bottom: this.safeBottom + 20 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
    .linearGradient({
      angle: 180,
      colors: [
        [$r('app.color.login_bg_0'), 0.0],
        [$r('app.color.login_bg_1'), 0.28],
        [$r('app.color.login_bg_2'), 0.62],
        [$r('app.color.login_bg_3'), 1.0]
      ]
    })
  }

  build() {
    this.LoginRoot()
  }
}
