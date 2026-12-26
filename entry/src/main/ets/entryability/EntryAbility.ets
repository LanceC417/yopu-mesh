import { hasAcceptedPrivacy, PRIVACY_ACCEPTED_EVENT } from '../common/FirstLaunchPrivacy';
import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { display, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  APPEARANCE_SYSTEM,
  applyColorMode,
  applyLanguage,
  applySystemBars,
  isEffectiveDark
} from '../common/Appearance';
import { NativeCore } from '../engine/NativeCore';
import { MeshStore } from '../engine/MeshStore';

const DOMAIN = 0x0000;

export default class EntryAbility extends UIAbility {
  private privacyAccepted: boolean = false;
  private readonly onPrivacyAccepted = (): void => {
    this.privacyAccepted = hasAcceptedPrivacy(this.context);
    if (this.privacyAccepted) this.preparePrivacyBusiness();
  };
  private mainWindow: window.Window | null = null;
  private stage: window.WindowStage | null = null;
  private appearanceMode: string = APPEARANCE_SYSTEM;
  private readonly onAvoidAreaChange = (): void => {
    if (this.mainWindow !== null) {
      this.readInsets(this.mainWindow);
    }
  };

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.privacyAccepted = hasAcceptedPrivacy(this.context);
    try { this.context.eventHub.on(PRIVACY_ACCEPTED_EVENT, this.onPrivacyAccepted); } catch (_) {}
    AppStorage.setOrCreate<number>('safeTop', 0);
    AppStorage.setOrCreate<number>('safeBottom', 0);
    AppStorage.setOrCreate<number>('safeLeft', 0);
    AppStorage.setOrCreate<number>('safeRight', 0);
    // 在首帧前读取已保存的外观与语言，避免启动后闪一下默认主题。
    try {
      const prefs = preferences.getPreferencesSync(this.context, { name: 'ymesh_store' });
      this.appearanceMode = String(prefs.getSync('appearance', APPEARANCE_SYSTEM));
      const language = String(prefs.getSync('language', 'system'));
      const appContext = this.context.getApplicationContext();
      applyColorMode(appContext, this.appearanceMode);
      applyLanguage(appContext, language);
    } catch (error) {
      hilog.warn(DOMAIN, 'YMesh', 'apply appearance/language failed: %{public}s', JSON.stringify(error));
    }
    if (this.privacyAccepted) this.preparePrivacyBusiness();
  }

  private preparePrivacyBusiness(): void {
    try {
      const version = NativeCore.version();
      const probe = NativeCore.status();
      hilog.info(DOMAIN, 'YMesh', 'native core version=%{public}s phase=%{public}s', version, probe.phase);
    } catch (error) {
      hilog.error(DOMAIN, 'YMesh', 'native core load failed: %{public}s', JSON.stringify(error));
    }
    hilog.info(DOMAIN, 'YMesh', 'EntryAbility onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.stage = windowStage;
    try {
      const mainWindow = windowStage.getMainWindowSync();
      this.mainWindow = mainWindow;
      this.enterFullScreen(mainWindow);
    } catch (error) {
      hilog.error(DOMAIN, 'YMesh', 'getMainWindowSync failed: %{public}s', JSON.stringify(error));
    }

    windowStage.loadContent(this.privacyAccepted ? 'pages/Index' : 'pages/PrivacyConsent', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'YMesh', 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      if (this.mainWindow !== null) {
        this.readInsets(this.mainWindow);
      }
      hilog.info(DOMAIN, 'YMesh', 'Index loaded');
    });
  }

  onForeground(): void {
    if (this.privacyAccepted) MeshStore.getInstance().onAppForeground();
  }

  onBackground(): void {
    if (this.privacyAccepted) MeshStore.getInstance().onAppBackground();
  }

  onDestroy(): void {
    try { this.context.eventHub.off(PRIVACY_ACCEPTED_EVENT, this.onPrivacyAccepted); } catch (_) {}
    if (this.privacyAccepted) MeshStore.getInstance().onAppDestroyed();
  }

  onWindowStageDestroy(): void {
    if (this.mainWindow !== null) {
      try {
        this.mainWindow.off('avoidAreaChange', this.onAvoidAreaChange);
      } catch (_) {
        // Window already released by the framework.
      }
    }
    this.mainWindow = null;
    this.stage = null;
  }

  /** Draw edge to edge under transparent system bars; pages lay out against the reported insets. */
  private enterFullScreen(win: window.Window): void {
    if (canIUse('SystemCapability.WindowManager.WindowManager.Core')) {
      try {
        win.setWindowLayoutFullScreen(true).catch((error: BusinessError) => {
          hilog.warn(DOMAIN, 'YMesh', 'setWindowLayoutFullScreen failed: %{public}s', JSON.stringify(error));
        });
      } catch (error) {
        hilog.warn(DOMAIN, 'YMesh', 'setWindowLayoutFullScreen unavailable: %{public}s', JSON.stringify(error));
      }
      // 系统栏图标明暗跟随外观设置：浅色主题用深色图标，深色主题用浅色图标。
      applySystemBars(win, isEffectiveDark(this.appearanceMode, this.context));
    }
    this.readInsets(win);
    try {
      win.on('avoidAreaChange', this.onAvoidAreaChange);
    } catch (error) {
      hilog.warn(DOMAIN, 'YMesh', 'avoidAreaChange unavailable: %{public}s', JSON.stringify(error));
    }
  }

  /** Publish the union of status bar, cutout and gesture indicator insets as vp values. */
  private readInsets(win: window.Window): void {
    let density: number = 1;
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      density = d.densityPixels > 0 ? d.densityPixels : 1;
    } catch (error) {
      hilog.warn(DOMAIN, 'YMesh', 'getDefaultDisplaySync failed: %{public}s', JSON.stringify(error));
    }

    let topPx: number = 0;
    let bottomPx: number = 0;
    let leftPx: number = 0;
    let rightPx: number = 0;
    let observed: boolean = false;

    try {
      const system: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      topPx = Math.max(topPx, system.topRect.height);
      bottomPx = Math.max(bottomPx, system.bottomRect.height);
      leftPx = Math.max(leftPx, system.leftRect.width);
      rightPx = Math.max(rightPx, system.rightRect.width);
      observed = true;
    } catch (error) {
      hilog.warn(DOMAIN, 'YMesh', 'system inset failed: %{public}s', JSON.stringify(error));
    }
    try {
      const cutout: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      topPx = Math.max(topPx, cutout.topRect.height);
      bottomPx = Math.max(bottomPx, cutout.bottomRect.height);
      leftPx = Math.max(leftPx, cutout.leftRect.width);
      rightPx = Math.max(rightPx, cutout.rightRect.width);
      observed = true;
    } catch (error) {
      hilog.warn(DOMAIN, 'YMesh', 'cutout inset failed: %{public}s', JSON.stringify(error));
    }
    try {
      const indicator: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      bottomPx = Math.max(bottomPx, indicator.bottomRect.height);
      leftPx = Math.max(leftPx, indicator.leftRect.width);
      rightPx = Math.max(rightPx, indicator.rightRect.width);
      observed = true;
    } catch (error) {
      hilog.warn(DOMAIN, 'YMesh', 'navigation indicator inset failed: %{public}s', JSON.stringify(error));
    }
    if (!observed) {
      return;
    }
    AppStorage.setOrCreate<number>('safeTop', topPx / density);
    AppStorage.setOrCreate<number>('safeBottom', bottomPx / density);
    AppStorage.setOrCreate<number>('safeLeft', leftPx / density);
    AppStorage.setOrCreate<number>('safeRight', rightPx / density);
  }
}
