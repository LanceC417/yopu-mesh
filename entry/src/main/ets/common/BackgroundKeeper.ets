import { common, WantAgent, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 真实的后台保活：连接期间在应用退到后台时向系统申请 dataTransfer 长时任务，
 * 系统会保留进程与内核连接（并显示一条系统常驻通知）；回到前台或断开时释放。
 * 申请/释放状态机可处理「申请尚未完成就收到停止」「释放失败重试」，不会漏停或误报已停止。
 * 同时监听系统继续任务取消事件并按需查询当前任务，避免系统回收后本地状态一直为真或反复重试申请。
 */
class BackgroundKeeper {
  private active: boolean = false;
  private pendingStart: Promise<boolean> | null = null;
  private pendingStop: Promise<boolean> | null = null;
  private desired: boolean = false;
  private taskId: number = -1;
  private cancelListener: ((info: backgroundTaskManager.ContinuousTaskCancelInfo) => void) | null = null;
  private cancelCallback: (() => void) | null = null;
  private systemCancelled: boolean = false;
  private sawCancelDuringTransition: boolean = false;

  isActive(): boolean {
    return this.active;
  }

  isStarting(): boolean {
    return this.pendingStart !== null;
  }

  /** 之前请求停止但释放失败，仍需重试。 */
  needsStop(): boolean {
    return !this.desired && this.active && this.pendingStop === null && this.pendingStart === null;
  }

  /** 系统明确取消连续任务时通知状态中心，避免对已取消任务反复自动申请。 */
  setOnSystemCancel(callback: (() => void) | null): void {
    this.cancelCallback = callback;
  }

  /** 绑定系统连续任务取消监听（幂等）；生命周期内仅注册一次。 */
  bind(context: common.UIAbilityContext): void {
    if (this.cancelListener !== null) {
      return;
    }
    const listener = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      this.handleSystemCancel(info);
    };
    try {
      backgroundTaskManager.on('continuousTaskCancel', listener);
      this.cancelListener = listener;
    } catch (error) {
      const err = error as BusinessError;
      console.warn('[YMesh] background cancel listener register failed code=' + err.code);
    }
  }

  /** 生命周期结束注销系统监听，避免持有旧上下文或重复注册。 */
  unbind(): void {
    if (this.cancelListener !== null) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', this.cancelListener);
      } catch (error) {
        const err = error as BusinessError;
        console.warn('[YMesh] background cancel listener unregister failed code=' + err.code);
      }
      this.cancelListener = null;
    }
  }

  private notifySystemCancel(): void {
    if (this.cancelCallback !== null) {
      try {
        this.cancelCallback();
      } catch (error) {
        // 监听者异常不能破坏保活状态机。
      }
    }
  }

  private handleSystemCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): void {
    const cancelId: number = info !== undefined && info !== null && typeof info.id === 'number' ? info.id : -1;
    // 只处理当前这条连续任务的取消；其他任务 ID 的取消不影响本地保活。
    if (cancelId >= 0 && this.taskId >= 0 && cancelId !== this.taskId) {
      return;
    }
    this.systemCancelled = true;
    if (this.pendingStart !== null || this.pendingStop !== null) {
      // 申请/释放进行中：先记录，等状态机完成后按系统实际任务核对，避免竞态误判。
      this.sawCancelDuringTransition = true;
    } else {
      this.active = false;
      this.taskId = -1;
    }
    this.notifySystemCancel();
  }

  /** 按需查询系统当前连续任务，核对本地 active 与任务标识是否一致。 */
  async reconcile(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(context);
      let foundId: number = -1;
      for (let i = 0; i < tasks.length; i++) {
        const item = tasks[i];
        const modes: string[] = item.backgroundModes !== undefined && item.backgroundModes !== null
          ? item.backgroundModes : [];
        if (modes.indexOf('dataTransfer') < 0) {
          continue;
        }
        if (this.taskId >= 0 && item.continuousTaskId !== this.taskId) {
          continue;
        }
        foundId = item.continuousTaskId;
        break;
      }
      if (foundId >= 0) {
        if (this.pendingStart === null && this.pendingStop === null) {
          this.active = true;
          this.taskId = foundId;
          this.systemCancelled = false;
        }
        return true;
      }
      if (this.pendingStart === null && this.pendingStop === null) {
        const wasActive = this.active;
        this.active = false;
        this.taskId = -1;
        if (wasActive) {
          this.notifySystemCancel();
        }
      }
      return false;
    } catch (error) {
      const err = error as BusinessError;
      console.warn('[YMesh] background task query failed code=' + err.code);
      return this.active;
    }
  }

  private async doStart(context: common.UIAbilityContext): Promise<boolean> {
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
      const notification = await backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent);
      this.taskId = notification !== undefined && notification !== null &&
        typeof notification.continuousTaskId === 'number' ? notification.continuousTaskId : -1;
      this.active = true;
      this.systemCancelled = false;
      console.info('[YMesh] background continuous task started');
      return true;
    } catch (error) {
      const err = error as BusinessError;
      console.warn('[YMesh] background task start failed code=' + err.code);
      this.active = false;
      this.taskId = -1;
      return false;
    }
  }

  private async doStop(context: common.UIAbilityContext): Promise<boolean> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      this.active = false;
      this.taskId = -1;
      console.info('[YMesh] background continuous task stopped');
      return true;
    } catch (error) {
      const err = error as BusinessError;
      console.warn('[YMesh] background task stop failed code=' + err.code);
      // 释放失败保留 active 状态，等待下次重试，不能假装已停止。
      return false;
    }
  }

  async start(context: common.UIAbilityContext): Promise<boolean> {
    this.desired = true;
    this.bind(context);
    if (this.pendingStop !== null) {
      await this.pendingStop;
    }
    if (this.active) {
      return true;
    }
    if (this.pendingStart !== null) {
      return await this.pendingStart;
    }
    const task = this.doStart(context);
    this.pendingStart = task;
    let ok = false;
    try {
      ok = await task;
    } catch (error) {
      ok = false;
    } finally {
      if (this.pendingStart === task) {
        this.pendingStart = null;
      }
    }
    if (!ok) {
      if (this.sawCancelDuringTransition) {
        this.sawCancelDuringTransition = false;
        await this.reconcile(context);
      }
      return false;
    }
    if (this.sawCancelDuringTransition || this.systemCancelled) {
      // 申请期间收到系统取消或停止：以系统实际任务为准，不能误报仍在保活。
      this.sawCancelDuringTransition = false;
      const stillActive = await this.reconcile(context);
      if (!stillActive) {
        return false;
      }
    }
    if (!this.desired) {
      // 申请期间收到停止请求：申请迟到成功后立即补偿释放。
      await this.stop(context);
      return false;
    }
    return true;
  }

  async stop(context: common.UIAbilityContext): Promise<boolean> {
    this.desired = false;
    if (this.pendingStart !== null) {
      try {
        await this.pendingStart;
      } catch (error) {
        // 申请失败则无任务需要释放。
      }
    }
    if (this.sawCancelDuringTransition || this.systemCancelled) {
      this.sawCancelDuringTransition = false;
      const stillActive = await this.reconcile(context);
      if (!stillActive) {
        return true;
      }
    }
    if (this.pendingStop !== null) {
      return await this.pendingStop;
    }
    if (!this.active) {
      return true;
    }
    const task = this.doStop(context);
    this.pendingStop = task;
    let ok = false;
    try {
      ok = await task;
    } catch (error) {
      ok = false;
    } finally {
      if (this.pendingStop === task) {
        this.pendingStop = null;
      }
    }
    if (!ok) {
      // 释放失败时核对系统任务：系统已明确取消/回收则同步为已停止，否则保留重试状态。
      const stillActive = await this.reconcile(context);
      if (!stillActive) {
        return true;
      }
    }
    return ok;
  }

  /** 系统回收导致任务已不存在时同步本地状态（仅后续 stop 失败确认后调用）。 */
  markInactive(): void {
    if (this.pendingStart === null && this.pendingStop === null) {
      this.active = false;
      this.taskId = -1;
    }
  }
}

export const backgroundKeeper: BackgroundKeeper = new BackgroundKeeper();
