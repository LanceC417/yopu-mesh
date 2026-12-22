import {
  createEnv,
  makeSignedInEnv,
  bootSignedIn,
  connectStore,
  check,
  equal
} from './harness.mjs';

function keeperOf(env) {
  return env.load('entry/src/main/ets/common/BackgroundKeeper.ets').backgroundKeeper;
}

export const tests = [
  {
    name: '06 BackgroundKeeper：申请中收到停止，迟到成功后立即补偿释放',
    fn: async () => {
      const env = createEnv();
      const keeper = keeperOf(env);
      const gate = env.deferred();
      env.bg.startImpl = () => gate.promise;
      const starting = keeper.start(env.context);
      await env.flush();
      equal(keeper.isStarting(), true, 'start pending');
      const stopping = keeper.stop(env.context);
      gate.resolve();
      const startResult = await starting;
      const stopResult = await stopping;
      equal(startResult, false, 'start returns false when stop requested during start');
      equal(stopResult, true, 'compensating stop succeeds');
      equal(keeper.isActive(), false, 'no active task remains');
      equal(keeper.needsStop(), false, 'no pending stop remains');
      equal(env.bg.startCalls, 1, 'single start call');
      check(env.bg.stopCalls >= 1, 'stop called to compensate');
    }
  },
  {
    name: '06 BackgroundKeeper：申请失败无残留，停止失败保留重试状态',
    fn: async () => {
      const env = createEnv();
      const keeper = keeperOf(env);
      env.bg.startImpl = () => {
        throw new Error('start denied');
      };
      equal(await keeper.start(env.context), false, 'start failure reported');
      equal(keeper.isActive(), false, 'not active after failed start');
      equal(keeper.isStarting(), false, 'not starting after failure');
      equal(keeper.needsStop(), false, 'nothing to stop after failed start');
      env.bg.startImpl = null;
      equal(await keeper.start(env.context), true, 'start succeeds');
      equal(keeper.isActive(), true, 'active');
      env.bg.stopImpl = () => {
        throw new Error('stop failed');
      };
      equal(await keeper.stop(env.context), false, 'stop failure reported');
      equal(keeper.isActive(), true, 'still active after failed stop');
      equal(keeper.needsStop(), true, 'needs retry after failed stop');
      env.bg.stopImpl = null;
      equal(await keeper.stop(env.context), true, 'stop retry succeeds');
      equal(keeper.isActive(), false, 'inactive after retry');
      equal(keeper.needsStop(), false, 'retry state cleared');
    }
  },
  {
    name: '06 BackgroundKeeper：系统回收同步本地状态',
    fn: async () => {
      const env = createEnv();
      const keeper = keeperOf(env);
      await keeper.start(env.context);
      equal(keeper.isActive(), true, 'active before reclaim');
      keeper.markInactive();
      equal(keeper.isActive(), false, 'marked inactive after system reclaim');
      equal(keeper.isStarting(), false, 'no starting pending');
    }
  },
  {
    name: '06 后台任务：连接时申请，关闭保活不切断连接并释放任务，重新开启再申请',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      await env.flush();
      equal(store.getSnapshot().connection, 2, 'connected');
      equal(keeperOf(env).isActive(), true, 'background task requested while connected');
      const startCalls = env.bg.startCalls;
      store.setBackgroundKeepAlive(false);
      await env.flush();
      equal(store.getSnapshot().connection, 2, 'connection not cut by disabling keep alive');
      equal(keeperOf(env).isActive(), false, 'task stopped when keep alive disabled');
      check(env.bg.stopCalls >= 1, 'stop requested');
      store.setBackgroundKeepAlive(true);
      await env.flush();
      equal(keeperOf(env).isActive(), true, 'task restarted when keep alive re-enabled');
      check(env.bg.startCalls > startCalls, 'new start call recorded');
    }
  },
  {
    name: '06 后台任务：连接中且前台不申请，退后台申请，取消后释放；申请失败可重试',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.auto = (entry) => {
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        return undefined;
      };
      store.setConnected(true);
      await env.flush();
      equal(store.getSnapshot().connection, 1, 'connecting');
      equal(env.bg.startCalls, 0, 'no background task for foreground connecting');
      store.onAppBackground();
      await env.flush();
      equal(env.bg.startCalls, 1, 'background task requested once in background');
      equal(keeperOf(env).isActive(), true, 'active in background');
      store.cancelConnect();
      await env.flush();
      equal(store.getSnapshot().connection, 0, 'cancel disconnected');
      equal(keeperOf(env).isActive(), false, 'task stopped after cancel');

      const env2 = makeSignedInEnv();
      const store2 = await bootSignedIn(env2);
      env2.bg.startImpl = () => {
        throw new Error('start failed');
      };
      await connectStore(env2, store2);
      await env2.flush();
      equal(keeperOf(env2).isActive(), false, 'failed start not active');
      check(store2.backgroundRetryTimer >= 0, 'background retry scheduled');
      env2.bg.startImpl = null;
      await env2.advance(3100);
      equal(keeperOf(env2).isActive(), true, 'retry started task');
      equal(store2.backgroundRetryTimer, -1, 'retry timer cleared');
      equal(store2.getSnapshot().connection, 2, 'connection intact');
    }
  },
  {
    name: '06 后台任务：释放失败保留重试状态并在下次同步重试',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      await env.flush();
      equal(keeperOf(env).isActive(), true, 'active before stop');
      env.bg.stopImpl = () => {
        throw new Error('stop failed');
      };
      store.setBackgroundKeepAlive(false);
      await env.flush();
      equal(keeperOf(env).isActive(), true, 'still active after stop failure');
      equal(keeperOf(env).needsStop(), true, 'needs stop retry');
      check(store.backgroundRetryTimer >= 0, 'retry timer scheduled');
      env.bg.stopImpl = null;
      await env.advance(3100);
      equal(keeperOf(env).isActive(), false, 'retry stopped task');
      equal(store.backgroundRetryTimer, -1, 'timer cleared after success');
    }
  },
  {
    name: '06 后台预热：断开状态退后台释放预热并确认，失败保留重试并恢复响应前台',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      equal(store.warmStarted, true, 'warm started after login');
      let releaseResult = 'ERR:stop';
      env.rpc.auto = (entry) => {
        if (entry.command === 'release') return releaseResult;
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return 'OK';
      };
      store.onAppBackground();
      await env.flush();
      equal(store.warmReleasePending, true, 'release failure retained');
      check(store.warmReleaseTimer >= 0, 'warm release retry scheduled');
      equal(store.warmStarted, true, 'warm not marked stopped without confirmation');
      releaseResult = 'OK';
      await env.advance(3100);
      equal(store.warmReleasePending, false, 'release retry succeeded');
      equal(store.warmStarted, false, 'warm stopped after confirmation');
      equal(store.warmReleaseTimer, -1, 'timer cleared');
      check(env.commandsOf('release').length >= 2, 'release retried');
      check(env.vpn.stopCalls.length >= 1, 'extension stop confirmed');

      const env2 = makeSignedInEnv();
      const store2 = await bootSignedIn(env2);
      let failRelease = true;
      env2.rpc.auto = (entry) => {
        if (entry.command === 'release') return failRelease ? 'ERR:stop' : 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return 'OK';
      };
      store2.onAppBackground();
      await env2.flush();
      check(store2.warmReleaseTimer >= 0, 'pending release retry');
      store2.onAppForeground();
      equal(store2.warmReleaseTimer, -1, 'foreground cancels warm release retry');
      equal(store2.warmReleasePending, false, 'pending flag cleared on foreground');
      failRelease = false;
      await env2.advance(4000);
      equal(store2.warmReleasePending, false, 'no stale retry release while foreground');
    }
  },
  {
    name: '06 后台任务：系统取消事件按 taskId 过滤，抑制自动重申请并在前台恢复',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      const keeper = keeperOf(env);
      equal(env.bg.listeners.length, 1, 'Store.init registered continuousTaskCancel listener');
      await connectStore(env, store);
      await env.flush();
      equal(keeper.isActive(), true, 'task active after connect');
      env.bg.emitCancel({ id: 99 });
      equal(keeper.isActive(), true, 'cancel for other task id ignored');
      equal(store.backgroundTaskSuppressed, false, 'unrelated cancel does not suppress');
      env.bg.emitCancel({ id: 42 });
      equal(keeper.isActive(), false, 'system cancel marks keeper inactive');
      equal(store.backgroundTaskSuppressed, true, 'Store suppressed after system cancel');
      const startCalls = env.bg.startCalls;
      store.setAutoReconnect(false);
      await env.flush();
      equal(env.bg.startCalls, startCalls, 'suppressed store does not auto re-request task');
      equal(keeper.isActive(), false, 'no task recreated while suppressed');
      store.onAppForeground();
      await env.flush();
      check(env.bg.startCalls > startCalls, 'foreground resets suppression and re-requests task');
      equal(keeper.isActive(), true, 'task active again after foreground');
      equal(store.backgroundTaskSuppressed, false, 'suppression cleared on foreground');
      store.onAppDestroyed();
      equal(env.bg.listeners.length, 0, 'destroy unregisters cancel listener');
    }
  },
  {
    name: '06 后台任务：申请期间系统取消且系统无任务时 start 返回 false',
    fn: async () => {
      const env = createEnv();
      const keeper = keeperOf(env);
      const gate = env.deferred();
      env.bg.startImpl = () => gate.promise;
      env.bg.getAllImpl = () => [];
      const starting = keeper.start(env.context);
      await env.flush();
      equal(keeper.isStarting(), true, 'start pending');
      env.bg.emitCancel({ id: 42 });
      gate.resolve();
      const started = await starting;
      equal(started, false, 'start must not report success after system cancel');
      equal(keeper.isActive(), false, 'reconciled inactive');
      equal(keeper.needsStop(), false, 'no pending stop state');
    }
  },
  {
    name: '06 后台任务：释放失败但系统任务已不存在时确认已停止',
    fn: async () => {
      const env = createEnv();
      const keeper = keeperOf(env);
      await keeper.start(env.context);
      equal(keeper.isActive(), true, 'task active');
      env.bg.getAllImpl = () => [];
      env.bg.stopImpl = () => {
        throw new Error('stop failed');
      };
      const stopped = await keeper.stop(env.context);
      equal(stopped, true, 'reconcile confirms system task gone');
      equal(keeper.isActive(), false, 'local state synced inactive');
      equal(keeper.needsStop(), false, 'no stop retry remains');
    }
  }
];
