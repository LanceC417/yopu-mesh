import { bundleManager } from '@kit.AbilityKit';

export const REPO_URL: string = 'https://github.com/LanceC417/yopu-mesh';
export const UPSTREAM_URL: string = 'https://github.com/tailscale/tailscale-rs';

/** 版本号来自打包产物，读取失败时才回退到与 AppScope/app.json5 一致的文本；括号随当前语言用全角或半角。 */
export function appVersionLabel(language?: string): string {
  const code = language !== undefined ? language : (AppStorage.get<string>('appLangCode') ?? 'zh');
  const left = code === 'en' ? ' (' : '（';
  const right = code === 'en' ? ')' : '）';
  try {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    return info.versionName + left + info.versionCode + right;
  } catch (error) {
    console.warn('[YMesh] read bundle version failed: ' + (error as Error).message);
    return '0.1.3' + left + '1000004' + right;
  }
}
