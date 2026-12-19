// 开屏层：系统启动窗只露背景，品牌标志由应用首帧全窗双轴居中绘制。
// 256px 画布实际像素（px2vp(256)），素材为 256×256 透明画布、主体约 160px，见《开屏统一规范》。
@Component
export struct SplashOverlay {
  build() {
    Column() {
      Image($r('app.media.startup_logo'))
        .width(this.getUIContext().px2vp(256))
        .height(this.getUIContext().px2vp(256))
        .objectFit(ImageFit.Contain)
        .interpolation(ImageInterpolation.High)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('app.color.start_window_background'))
  }
}
