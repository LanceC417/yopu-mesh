import { common } from '@kit.AbilityKit';
import { SplashOverlay } from '../components/SplashOverlay';
import { DevicesPage } from './DevicesPage';
import { LoginPage } from './LoginPage';
import { initialSnapshot, LoginStage, MeshSnapshot } from '../engine/MeshTypes';
import { MeshStore } from '../engine/MeshStore';

/**
 * 首帧由开屏层占位约 1000ms（回前台不重播），随后按登录态进入登录页或主界面。
 * 状态统一来自 MeshStore：未登录显示 LoginPage；已登录显示 DevicesPage（设备 / 设备详情 / 设置 / 关于）。
 */
@Entry
@Component
struct Index {
  @State snapshot: MeshSnapshot = initialSnapshot();
  @State splashDone: boolean = false;
  private splashTimer: number = -1;
  private readonly store: MeshStore = MeshStore.getInstance();
  private readonly onSnapshot: (snapshot: MeshSnapshot) => void = (snapshot: MeshSnapshot): void => {
    this.snapshot = snapshot;
  };

  private beginSplash(): void {
    if (this.splashDone || this.splashTimer >= 0) {
      return;
    }
    this.splashTimer = setTimeout(() => {
      this.splashTimer = -1;
      this.splashDone = true;
    }, 1000);
  }

  aboutToAppear(): void {
    this.snapshot = this.store.getSnapshot();
    this.store.subscribe(this.onSnapshot);
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.store.init(context).catch((error: Error) => {
        console.warn('[Index] store init failed: ' + error.message);
        this.store.markInitialized();
      });
    } catch (error) {
      console.warn('[Index] host context unavailable: ' + (error as Error).message);
      this.store.markInitialized();
    }
  }

  aboutToDisappear(): void {
    this.store.unsubscribe(this.onSnapshot);
    if (this.splashTimer >= 0) {
      clearTimeout(this.splashTimer);
      this.splashTimer = -1;
    }
  }

  build() {
    Stack() {
      if (!this.splashDone || !this.snapshot.initialized) {
        SplashOverlay()
          .onAppear(() => this.beginSplash())
      } else if (this.snapshot.loginStage === LoginStage.SignedIn) {
        DevicesPage()
      } else {
        LoginPage()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.app_background'))
  }
}
