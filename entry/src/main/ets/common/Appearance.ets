import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { i18n } from '@kit.LocalizationKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';

export const APPEARANCE_SYSTEM: string = 'system';
export const APPEARANCE_LIGHT: string = 'light';
export const APPEARANCE_DARK: string = 'dark';
export const LANGUAGE_SYSTEM: string = 'system';
export const LANGUAGE_ZH: string = 'zh';
export const LANGUAGE_EN: string = 'en';

/** 当前生效语言码（zh/en）：显式选择优先，跟随系统时读取系统语言。 */
export function effectiveLangCode(mode: string): string {
  if (mode === LANGUAGE_ZH) {
    return 'zh';
  }
  if (mode === LANGUAGE_EN) {
    return 'en';
  }
  try {
    const sys = i18n.System.getSystemLanguage();
    return sys.toLowerCase().startsWith('zh') ? 'zh' : 'en';
  } catch (error) {
    return 'zh';
  }
}

/** 应用语言设置：显式选择写入应用语言；跟随系统时回到系统当前语言。 */
export function applyLanguage(appContext: common.ApplicationContext, mode: string): void {
  const code = effectiveLangCode(mode);
  AppStorage.setOrCreate<string>('appLangCode', code);
  AppStorage.setOrCreate<string>('appLanguage', mode);
  try {
    if (mode === LANGUAGE_ZH) {
      appContext.setLanguage('zh-Hans');
    } else if (mode === LANGUAGE_EN) {
      appContext.setLanguage('en-US');
    } else {
      appContext.setLanguage(i18n.System.getSystemLanguage());
    }
  } catch (error) {
    console.warn('[YMesh] applyLanguage failed: ' + (error as Error).message);
  }
}

/** 判断当前生效外观是否为深色（跟随系统时读取 Ability 配置里的 colorMode）。 */
export function isEffectiveDark(mode: string, context?: common.UIAbilityContext): boolean {
  if (mode === APPEARANCE_DARK) {
    return true;
  }
  if (mode === APPEARANCE_LIGHT) {
    return false;
  }
  try {
    if (context !== undefined &&
      context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK) {
      return true;
    }
  } catch (error) {
    // 读取配置失败时按浅色处理。
  }
  return false;
}

/** 应用深浅外观：浅色 / 深色显式设置，跟随系统交给系统默认。 */
export function applyColorMode(appContext: common.ApplicationContext, mode: string): void {
  AppStorage.setOrCreate<string>('appAppearance', mode);
  try {
    if (mode === APPEARANCE_DARK) {
      appContext.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    } else if (mode === APPEARANCE_LIGHT) {
      appContext.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
    } else {
      appContext.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    }
  } catch (error) {
    console.warn('[YMesh] applyColorMode failed: ' + (error as Error).message);
  }
}

/** 同步状态栏、导航栏图标明暗，保证浅色背景上图标清晰。 */
export function applySystemBars(win: window.Window, dark: boolean): void {
  if (deviceInfo.deviceType === '2in1' || !canIUse('SystemCapability.WindowManager.WindowManager.Core')) {
    return;
  }
  try {
    win.setWindowSystemBarProperties({
      statusBarColor: '#00000000',
      statusBarContentColor: dark ? '#FFFFFF' : '#000000',
      navigationBarColor: '#00000000',
      navigationBarContentColor: dark ? '#FFFFFF' : '#000000'
    }).catch((error: Error) => {
      console.warn('[YMesh] setWindowSystemBarProperties failed: ' + error.message);
    });
  } catch (error) {
    console.warn('[YMesh] setWindowSystemBarProperties unavailable: ' + (error as Error).message);
  }
}

/** 按外观设置刷新当前窗口的系统栏图标明暗。 */
export function applySystemBarsForContext(context: common.UIAbilityContext, mode: string): void {
  try {
    const win = context.windowStage.getMainWindowSync();
    applySystemBars(win, isEffectiveDark(mode, context));
  } catch (error) {
    console.warn('[YMesh] system bars update failed: ' + (error as Error).message);
  }
}
