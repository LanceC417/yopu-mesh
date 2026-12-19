import { LengthMetrics, uiMaterial } from '@kit.ArkUI';

let cachedBarMaterial: SystemUiMaterial | undefined = undefined;
let barResolved: boolean = false;
let cachedControlMaterial: SystemUiMaterial | undefined = undefined;
let controlResolved: boolean = false;

/** 原生沉浸光感能力；不支持时返回 false，由调用方走实色/半透明兜底，不伪造材质。 */
export function immersiveSupported(): boolean {
  try {
    return uiMaterial.isImmersiveMaterialSupported();
  } catch (error) {
    return false;
  }
}

/** 顶栏使用的系统材质：薄档（THIN），兼顾通透与可见的磨砂层；不支持时返回 undefined。 */
export function barMaterial(): SystemUiMaterial | undefined {
  if (barResolved) {
    return cachedBarMaterial;
  }
  barResolved = true;
  try {
    if (uiMaterial.isImmersiveMaterialSupported()) {
      cachedBarMaterial = new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.THIN,
        interactive: false,
        lightEffect: {},
        applyShadow: false
      });
    }
  } catch (error) {
    cachedBarMaterial = undefined;
  }
  return cachedBarMaterial;
}

/** 标题栏圆形工具按钮使用的系统材质：常规厚度（REGULAR）并保留材质阴影，浅色模式下也能形成清晰玻璃感；按压光效取品牌绿。 */
export function controlMaterial(): SystemUiMaterial | undefined {
  if (controlResolved) {
    return cachedControlMaterial;
  }
  controlResolved = true;
  try {
    if (uiMaterial.isImmersiveMaterialSupported()) {
      cachedControlMaterial = new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.THIN,
        interactive: true,
        lightEffect: {},
        applyShadow: true
      });
    }
  } catch (error) {
    cachedControlMaterial = undefined;
  }
  return cachedControlMaterial;
}

/** 标题栏返回、设置等圆形工具按钮：支持时使用原生沉浸光感，不支持时退回同调半透明底。 */
class ControlButtonSurface implements AttributeModifier<ButtonAttribute> {
  applyNormalAttribute(instance: ButtonAttribute): void {
    const material = controlMaterial();
    if (material !== undefined) {
      instance.backgroundColor(Color.Transparent);
      instance.systemMaterial(material);
    } else {
      instance.backgroundColor($r('app.color.icon_bg'));
    }
  }
}

const controlButtonSurface: ControlButtonSurface = new ControlButtonSurface();

export function controlButtonModifier(): AttributeModifier<ButtonAttribute> {
  return controlButtonSurface;
}

/**
 * 一级页与二三级页共用的固定顶栏：STACK 层叠 + 渐进模糊，正文从顶栏后方经过。
 * 可用沉浸光感时不再设置实色 backgroundColor；不可用时退回主题半透明底色。
 */
export function navigationTitleOptions(): NavigationTitleOptions {
  const material = barMaterial();
  const options: NavigationTitleOptions = {
    barStyle: BarStyle.STACK,
    scrollEffectOptions: {
      scrollEffectType: ScrollEffectType.GRADUAL_BLUR,
      blurEffectiveStartOffset: LengthMetrics.vp(0),
      blurEffectiveEndOffset: LengthMetrics.vp(96)
    }
  };
  if (material !== undefined) {
    options.systemMaterial = material;
  } else {
    options.backgroundColor = $r('app.color.title_fallback');
  }
  return options;
}
