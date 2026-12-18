@Entry
@Component
struct Index {
  @State connected: boolean = false;

  build() {
    Column({ space: 16 }) {
      Text('YOPU组网')
        .fontSize(28)
        .fontWeight(FontWeight.Bold)
      Text('把你的设备组成只有你能访问的私人网络')
        .fontSize(14)
        .fontColor('#888888')
      Toggle({ type: ToggleType.Switch, isOn: this.connected })
        .onChange((isOn: boolean) => {
          this.connected = isOn;
          // TODO: 登录与连接逻辑（阶段1验证后接入 rust-core）
        })
      Text(this.connected ? '已连接（占位）' : '未连接')
        .fontSize(14)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }
}
