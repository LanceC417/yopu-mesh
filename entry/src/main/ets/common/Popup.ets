import { common } from '@kit.AbilityKit';
import { display, promptAction, UIContext, uiMaterial, window } from '@kit.ArkUI';
import { immersiveSupported } from './Surface';

/** 轻提示统一使用薄系统材质；不可用时保持位置与文案，只降级材质。 */
function toastMaterial(): SystemUiMaterial | undefined {
  if (!immersiveSupported()) {
    return undefined;
  }
  try {
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.THIN,
      interactive: false,
      applyShadow: true
    });
  } catch (error) {
    return undefined;
  }
}

/** 居中的模态弹窗材质：薄系统材质 + 深色玻璃着色。 */
export function dialogMaterial(): SystemUiMaterial | undefined {
  if (!immersiveSupported()) {
    return undefined;
  }
  try {
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
      materialColor: $r('app.color.dialog_glass_tint'),
      applyShadow: true,
      interactive: true,
      lightEffect: {}
    });
  } catch (error) {
    return undefined;
  }
}

/** 可用窗口高度的上三分之一处，offset 以系统顶部安全区为起点、单位 px。 */
async function toastOffsetPx(context: UIContext): Promise<number> {
  try {
    const abilityContext = context.getHostContext();
    if (abilityContext) {
      const host = await window.getLastWindow(abilityContext);
      const bounds = host.getWindowProperties().windowRect;
      const system = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const cutout = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const nav = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const keyboard = host.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD);
      const top = Math.max(system.topRect.height, cutout.topRect.height);
      const bottom = Math.max(system.bottomRect.height, nav.bottomRect.height, keyboard.bottomRect.height);
      return Math.max(0, Math.round((bounds.height - top - bottom) / 3 - context.vp2px(18)));
    }
  } catch (error) {
    // 窗口尚未就绪时退回整屏三分之一，不回到底部提示。
  }
  try {
    return Math.max(0, Math.round(display.getDefaultDisplaySync().height / 3 - context.vp2px(18)));
  } catch (error) {
    return 0;
  }
}

export function showAppToast(context: UIContext, message: ResourceStr): void {
  void (async (): Promise<void> => {
    const offset = await toastOffsetPx(context);
    const options: promptAction.ShowToastOptions = {
      message: message,
      duration: 2000,
      alignment: Alignment.Top,
      offset: { dx: 0, dy: offset }
    };
    const prompt = context.getPromptAction();
    const material = toastMaterial();
    if (material !== undefined) {
      options.systemMaterial = material;
      try {
        prompt.showToast(options);
        return;
      } catch (error) {
        options.systemMaterial = undefined;
      }
    }
    try {
      prompt.showToast(options);
    } catch (error) {
      // 提示失败不阻断业务。
    }
  })().catch(() => {});
}

export function dialogWidth(context: UIContext): Dimension {
  try {
    const host = context.getHostContext() as common.UIAbilityContext;
    const widthPx = host.windowStage.getMainWindowSync().getWindowProperties().windowRect.width;
    if (widthPx > 0) {
      return Math.min(480, Math.round(context.px2vp(widthPx) * 0.88));
    }
  } catch (error) {
    // 窗口不可读时使用比例宽度兜底。
  }
  return '88%';
}

export interface ConfirmDialogOptions {
  title: ResourceStr;
  message: ResourceStr;
  cancelText: ResourceStr;
  confirmText: ResourceStr;
  confirmColor?: ResourceColor;
}

/** 原生信息弹窗：标题 + 多段正文 + 单个确认按钮（用于声明收纳后的展开）。 */
export function showInfoDialog(context: UIContext, title: ResourceStr, message: string): void {
  const dialog: AlertDialogParamWithOptions = {
    title: title,
    message: message,
    autoCancel: true,
    alignment: DialogAlignment.Center,
    width: dialogWidth(context),
    buttonDirection: DialogButtonDirection.HORIZONTAL,
    buttons: [
      {
        value: $r('app.string.common_close'),
        fontColor: $r('app.color.text_secondary'),
        style: DialogButtonStyle.DEFAULT,
        action: () => {}
      },
      {
        value: $r('app.string.common_confirm'),
        fontColor: $r('app.color.brand_soft_text'),
        style: DialogButtonStyle.DEFAULT,
        action: () => {}
      }
    ]
  };
  const material = dialogMaterial();
  if (material !== undefined) {
    dialog.systemMaterial = material;
  } else {
    dialog.backgroundColor = $r('app.color.dialog_surface');
    dialog.backgroundBlurStyle = BlurStyle.NONE;
  }
  try {
    context.showAlertDialog(dialog);
  } catch (error) {
    // 弹窗不可用时静默失败。
  }
}

/** 原生 UIContext 确认框：标题 / 正文 / 并排文字按钮，取消与确认关系明确。 */
export function showConfirmDialog(context: UIContext, options: ConfirmDialogOptions): Promise<boolean> {
  return new Promise<boolean>((resolve: (confirmed: boolean) => void) => {
    const buttons: AlertDialogButtonOptions[] = [
      {
        value: options.cancelText,
        fontColor: $r('app.color.text_secondary'),
        style: DialogButtonStyle.DEFAULT,
        action: () => resolve(false)
      },
      {
        value: options.confirmText,
        fontColor: options.confirmColor !== undefined ? options.confirmColor : $r('app.color.brand_signal'),
        style: DialogButtonStyle.DEFAULT,
        action: () => resolve(true)
      }
    ];
    const dialog: AlertDialogParamWithOptions = {
      title: options.title,
      message: options.message,
      buttons: buttons,
      autoCancel: false,
      alignment: DialogAlignment.Center,
      width: dialogWidth(context),
      buttonDirection: DialogButtonDirection.HORIZONTAL,
      cancel: () => resolve(false)
    };
    const material = dialogMaterial();
    if (material !== undefined) {
      dialog.systemMaterial = material;
    } else {
      dialog.backgroundColor = $r('app.color.dialog_surface');
      dialog.backgroundBlurStyle = BlurStyle.NONE;
    }
    try {
      context.showAlertDialog(dialog);
    } catch (error) {
      resolve(false);
    }
  });
}
