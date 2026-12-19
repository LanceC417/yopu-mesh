import { UIContext } from '@kit.ArkUI';

/** 把带占位符的资源解析成当前语言的字符串，供状态字段与无障碍文本等需要 string 的位置使用。 */
export function localized(ui: UIContext, res: Resource, a?: string | number, b?: string | number,
  c?: string | number): string {
  try {
    const host = ui.getHostContext();
    if (host) {
      const rm = host.resourceManager;
      if (c !== undefined) {
        return rm.getStringSync(res.id, a as string | number, b as string | number, c as string | number);
      }
      if (b !== undefined) {
        return rm.getStringSync(res.id, a as string | number, b as string | number);
      }
      if (a !== undefined) {
        return rm.getStringSync(res.id, a as string | number);
      }
      return rm.getStringSync(res.id);
    }
  } catch (error) {
    // 资源解析失败时返回空串，由调用方使用静态兜底。
  }
  return '';
}
