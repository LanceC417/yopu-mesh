import { common, WantAgent, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 真实的后台保活：连接期间在应用退到后台时向系统申请 dataTransfer 长时任务，
 * 系统会保留进程与内核连接（并显示一条系统常驻通知）；回到前台或断开时释放。
 */
class BackgroundKeeper {
  private active: boolean = false;
  private pending: boolean = false;

  isActive(): boolean {
    return this.active;
  }

  async start(context: common.UIAbilityContext): Promise<boolean> {
    if (this.active) {
      return true;
    }
    if (this.pending) {
      return false;
    }
    this.pending = true;
    try {
      const agent: WantAgent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: context.applicationInfo.name,
          abilityName: 'EntryAbility'
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      await backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent);
      this.active = true;
      console.info('[YMesh] background continuous task started');
      return true;
    } catch (error) {
      const err = error as BusinessError;
      console.warn('[YMesh] background task start failed code=' + err.code + ' msg=' + err.message);
      return false;
    } finally {
      this.pending = false;
    }
  }

  async stop(context: common.UIAbilityContext): Promise<void> {
    if (!this.active) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      console.info('[YMesh] background continuous task stopped');
    } catch (error) {
      const err = error as BusinessError;
      console.warn('[YMesh] background task stop failed code=' + err.code + ' msg=' + err.message);
    } finally {
      this.active = false;
    }
  }
}

export const backgroundKeeper: BackgroundKeeper = new BackgroundKeeper();
