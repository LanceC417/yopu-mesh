import {
  createEnv,
  makeSignedInEnv,
  bootSignedIn,
  connectStore,
  check,
  equal
} from './harness.mjs';

const ACCOUNT_KEY = 'alice@example.test|tailnet.test.ts.net';

async function releaseOkEnv() {
  const env = makeSignedInEnv();
  env.rpc.auto = (entry) => {
    if (entry.command === 'release') return 'OK';
    if (entry.command === 'disconnect') return 'OK';
    if (entry.command === 'connect ') return 'OK';
    if (entry.command.startsWith('connect ')) return undefined;
    return 'OK';
  };
  return env;
}

export const tests = [
  {
    name: '03 备份：未登录或账户不匹配不调用内核，匹配时异步备份',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      equal(await store.backupIdentity('other|tailnet'), false, 'account mismatch rejected');
      equal(env.core.backupCalls, 0, 'no backup on mismatch');
      equal(await store.backupIdentity(ACCOUNT_KEY), true, 'backup succeeds');
      equal(env.core.backupCalls, 1, 'backup invoked once');
    }
  },
  {
    name: '03 恢复：未断开直接拒绝，不调用内核',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      const result = await store.restoreIdentity(ACCOUNT_KEY);
      equal(result, 'not_disconnected', 'connected restore rejected');
      equal(env.core.restoreCalls, 0, 'restore not called while connected');
      equal(store.getSnapshot().connection, 2, 'existing connection untouched');
    }
  },
  {
    name: '03 恢复：释放/后台停止未确认返回 release_failed 且不触碰身份',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.auto = (entry) => (entry.command === 'release' ? 'ERR:stop' : 'OK');
      const res = await store.restoreIdentity(ACCOUNT_KEY);
      equal(res, 'release_failed', 'release failure blocks restore');
      equal(env.core.restoreCalls, 0, 'restore not called');
      equal(store.getSnapshot().loginStage, 2, 'session retained after failure');
      equal(store.getSnapshot().account.loginName, 'alice@example.test', 'account retained');
      equal(env.prefs.data.get('signed_in'), true, 'prefs session retained');
      equal(env.prefs.data.get('login_name'), 'alice@example.test', 'login name retained');
    }
  },
  {
    name: '03 恢复：后台任务停止失败也阻止恢复',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      const keeper = env.load('entry/src/main/ets/common/BackgroundKeeper.ets').backgroundKeeper;
      await keeper.start(env.context);
      env.bg.stopImpl = () => {
        throw new Error('stop failed');
      };
      const res = await store.restoreIdentity(ACCOUNT_KEY);
      equal(res, 'release_failed', 'bg stop failure blocks restore');
      equal(env.core.restoreCalls, 0, 'restore not called');
      equal(env.prefs.data.get('signed_in'), true, 'session retained');
    }
  },
  {
    name: '03 恢复：内核校验失败保留原身份并恢复预热，返回 failed',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      const startCallsBefore = env.vpn.startCalls.length;
      env.core.restoreResult = 0;
      const res = await store.restoreIdentity(ACCOUNT_KEY);
      equal(res, 'failed', 'restore failure reported');
      equal(env.core.restoreCalls, 1, 'restore attempted');
      equal(store.getSnapshot().loginStage, 2, 'still signed in');
      equal(store.getSnapshot().account.loginName, 'alice@example.test', 'account preserved');
      equal(store.getSnapshot().connection, 0, 'still disconnected');
      equal(env.prefs.data.get('login_name'), 'alice@example.test', 'prefs session preserved');
      equal(env.prefs.data.get('tun_address'), '100.64.0.5', 'address preserved');
      await env.flush();
      check(env.vpn.startCalls.length > startCallsBefore, 'warm restarted after failed restore');
    }
  },
  {
    name: '03 恢复：成功时停稳确认后恢复、清除旧缓存并重新连接',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      env.core.restoreResult = 1;
      const res = await store.restoreIdentity(ACCOUNT_KEY);
      equal(res, 'ok', 'restore succeeds');
      equal(env.core.restoreCalls, 1, 'NAPI restore called once');
      check(env.vpn.stopCalls.length >= 1, 'release confirmed by stopping extension ability');
      check(env.rpc.commands.some((c) => c.command === 'release'), 'release RPC was confirmed before restore');
      equal(env.prefs.data.get('login_name'), '', 'old cached account cleared');
      equal(env.prefs.data.get('tun_address'), '', 'old tun address cleared');
      equal(store.getSnapshot().loginStage, 2, 'stays signed in for re-auth');
      equal(store.getSnapshot().connection, 1, 'started new session/connect flow');
      check(env.core.loginStarts.length >= 1, 'session refresh launched with restored identity');
    }
  },
  {
    name: '03 恢复：连点恢复第二个返回 busy，且仅调用一次内核恢复',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      const gate = env.deferred();
      env.core.restoreHook = () => gate.promise;
      const first = store.restoreIdentity(ACCOUNT_KEY);
      await env.flush();
      equal(env.core.restoreCalls, 1, 'first restore reached NAPI');
      const second = await store.restoreIdentity(ACCOUNT_KEY);
      equal(second, 'busy', 'concurrent restore rejected');
      equal(env.core.restoreCalls, 1, 'second restore did not call NAPI');
      gate.resolve(1);
      equal(await first, 'ok', 'first restore completes');
    }
  },
  {
    name: '03 退出：停稳/释放失败不调用 logout，保留会话并报 signout_failed',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.auto = (entry) => (entry.command === 'release' ? 'ERR:stop' : 'OK');
      const ok = await store.signOut();
      equal(ok, false, 'signOut reports failure');
      equal(env.core.logoutCalls, 0, 'logout not called without release confirmation');
      equal(store.getSnapshot().loginStage, 2, 'still signed in');
      equal(store.getSnapshot().connectionError, 'signout_failed', 'error surfaced');
      equal(env.prefs.data.get('signed_in'), true, 'prefs session retained');
    }
  },
  {
    name: '03 退出：后台任务未停稳不调用 logout',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      const keeper = env.load('entry/src/main/ets/common/BackgroundKeeper.ets').backgroundKeeper;
      await keeper.start(env.context);
      env.bg.stopImpl = () => {
        throw new Error('stop failed');
      };
      const ok = await store.signOut();
      equal(ok, false, 'signOut fails when bg stop fails');
      equal(env.core.logoutCalls, 0, 'logout not called');
      equal(store.getSnapshot().connectionError, 'signout_failed', 'error surfaced');
    }
  },
  {
    name: '03 退出：logout 部分失败进入 cleanupPending 并阻止旧会话复活，可继续清理',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      env.core.logoutResult = 0;
      const ok = await store.signOut();
      equal(ok, false, 'partial logout reported as failure');
      equal(env.core.logoutCalls, 1, 'logout invoked once');
      equal(store.getSnapshot().cleanupPending, true, 'cleanup pending set');
      equal(store.getSnapshot().loginStage, 0, 'signed out');
      equal(store.getSnapshot().loginError, 'cleanup_pending', 'cleanup prompt shown');
      equal(env.prefs.data.get('cleanup_pending'), true, 'cleanup pending persisted');
      equal(env.prefs.data.get('signed_in'), false, 'session removed from prefs');
      env.core.logoutResult = 1;
      const cleaned = await store.retryPendingCleanup();
      equal(cleaned, true, 'retry cleanup succeeds');
      equal(store.getSnapshot().cleanupPending, false, 'cleanup cleared');
      equal(env.prefs.data.get('cleanup_pending'), false, 'cleanup flag persisted false');
      equal(env.core.logoutCalls, 2, 'logout retried');
    }
  },
  {
    name: '03 退出：成功清理后清除会话与账户',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      env.core.logoutResult = 1;
      const ok = await store.signOut();
      equal(ok, true, 'signOut succeeds');
      equal(env.core.logoutCalls, 1, 'logout called');
      equal(store.getSnapshot().loginStage, 0, 'signed out');
      equal(store.getSnapshot().cleanupPending, false, 'no pending cleanup');
      equal(store.getSnapshot().account, null, 'account cleared');
      equal(env.prefs.data.get('signed_in'), false, 'signed_in false');
      equal(env.prefs.data.get('login_name'), '', 'login name cleared');
      equal(env.prefs.data.get('tun_address'), '', 'tun address cleared');
    }
  },
  {
    name: '03 互斥：退出进行中恢复返 busy，备份等待后因未登录失败且不调用内核',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      const gate = env.deferred();
      env.core.logoutHook = () => gate.promise;
      const signingOut = store.signOut();
      await env.flush();
      equal(env.core.logoutCalls, 1, 'logout pending');
      const restoreRes = await store.restoreIdentity(ACCOUNT_KEY);
      equal(restoreRes, 'busy', 'restore rejected while signOut holds identity lock');
      const backupPromise = store.backupIdentity(ACCOUNT_KEY);
      gate.resolve(1);
      equal(await signingOut, true, 'signOut completes');
      equal(await backupPromise, false, 'backup after signOut fails');
      equal(env.core.backupCalls, 0, 'no backup NAPI after signOut');
    }
  },
  {
    name: '03 退出：成功退出后重启保持清理标记为假，不误入清理流程',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      equal(await store.signOut(), true, 'signOut succeeds');
      equal(env.prefs.data.get('cleanup_pending'), false, 'cleanup flag stored as boolean false');
      const reboot = createEnv();
      for (const [k, v] of env.prefs.data) reboot.setPref(k, v);
      const next = await bootSignedIn(reboot);
      equal(next.getSnapshot().cleanupPending, false, 'reboot must not enter cleanup');
      equal(next.getSnapshot().loginStage, 0, 'reboot stays signed out');
    }
  },
  {
    name: '03 退出：偏好全部拒写时退出必须返回失败且禁止误报成功',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      env.prefs.failAllPuts = true;
      const result = await store.signOut();
      equal(result, false, 'signOut must report failure when persistence fails');
      equal(store.getSnapshot().cleanupPending, true, 'cleanup remains pending');
    }
  },
  {
    name: '03 互斥：身份恢复未完成时禁止启动连接，恢复完成后才可继续',
    fn: async () => {
      const env = await releaseOkEnv();
      const store = await bootSignedIn(env);
      const gate = env.deferred();
      env.core.restoreHook = () => gate.promise;
      const restore = store.restoreIdentity(ACCOUNT_KEY);
      await env.flush();
      equal(env.core.restoreCalls, 1, 'restore reached NAPI');
      store.setConnected(true);
      await env.flush();
      equal(env.commandsOf('connect ').length, 0, 'no connect during restore');
      gate.resolve(1);
      equal(await restore, 'ok', 'restore completes after gate');
    }
  }
];
