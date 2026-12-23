import {
  createEnv,
  Deferred,
  makeSignedInEnv,
  bootSignedIn,
  connectStore,
  confirmStatus,
  check,
  equal
} from './harness.mjs';

function freshEnvWithHost() {
  const env = createEnv();
  env.setPref('tun_hostname', 'ymesh-test');
  return env;
}

function installAcceptConnect(env, account = {}) {
  env.rpc.auto = (entry) => {
    if (entry.command.startsWith('connect ')) {
      const parts = entry.command.split(' ');
      env.setFileStatus(confirmStatus(env, entry.opId, {
        ipv4: parts[1],
        loginName: account.loginName || 'alice@example.test',
        displayName: account.displayName || 'Alice',
        tailnet: account.tailnet || 'tailnet.test.ts.net'
      }));
      return 'OK';
    }
    if (entry.command === 'disconnect') return 'OK';
    if (entry.command === 'release') return 'OK';
    if (entry.command === 'ping') return 'OK';
    if (entry.command === 'refresh') return 'OK';
    return undefined;
  };
}

function selfNodeFixture() {
  return {
    id: 'self-node-1',
    hostname: 'ymesh-test',
    dnsName: 'ymesh-test.tailnet.test.ts.net',
    ipv4: '100.64.0.5',
    ipv6: '',
    status: 'online',
    lastSeen: '',
    keyExpiry: '',
    tailnet: 'tailnet.test.ts.net',
    latencyMs: 12
  };
}

async function browserLogin(env, store) {
  installAcceptConnect(env);
  store.startBrowserAuth();
  await env.flush();
  env.setCoreStatus({
    phase: 'authorizing',
    authUrl: 'https://login.tailscale.com/a/test-browser',
    cached: false,
    updatedAtMs: env.clock.now,
    heartbeatMs: env.clock.now
  });
  await env.advance(300);
  env.setCoreStatus({
    phase: 'authorized',
    ipv4: '100.64.0.5',
    hostname: 'ymesh-test',
    tailnet: 'tailnet.test.ts.net',
    loginName: 'alice@example.test',
    displayName: 'Alice',
    avatarUrl: '',
    selfNode: selfNodeFixture(),
    cached: false,
    updatedAtMs: env.clock.now,
    heartbeatMs: env.clock.now
  });
  await env.advance(300);
  await env.flush();
  await env.advance(300);
  await env.flush();
}

export const tests = [
  {
    name: '普通退出不清除持久机器身份；明确重置才调用 forget',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      check(await store.signOut(), 'ordinary sign out');
      equal(env.core.logoutCalls, 1, 'ordinary logout');
      equal(env.core.forgetCalls, 0, 'persistent machine identity retained');
      equal(store.getSnapshot().loginStage, 0, 'signed out');
      check(await store.resetSignedOutIdentity(), 'explicit signed-out reset');
      equal(env.core.forgetCalls, 1, 'forget explicitly invoked');
      equal(store.getSnapshot().loginStage, 0, 'no auto login');
      equal(store.getSnapshot().connection, 0, 'no auto connect');
    }
  },
  {
    name: '明确清除已登录身份必须先停止连接并执行 forget',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      check(await store.signOut(true), 'explicit reset from settings');
      equal(env.core.forgetCalls, 1, 'forget invoked');
      equal(env.core.logoutCalls, 0, 'not ordinary logout');
      equal(store.getSnapshot().loginStage, 0, 'signed out');
      equal(store.getSnapshot().connection, 0, 'disconnected');
    }
  },
  {
    name: '首次浏览器授权在后台完成：回前台前不启动 VPN，关闭自动重连仍能首连',
    fn: async () => {
      const env = freshEnvWithHost();
      const store = await bootSignedIn(env);
      store.setAutoReconnect(false);
      installAcceptConnect(env);
      store.startBrowserAuth();
      await env.flush();
      env.setCoreStatus({ phase: 'authorizing', authUrl: 'https://login.tailscale.com/a/test-browser',
        cached: false, updatedAtMs: env.clock.now, heartbeatMs: env.clock.now });
      await env.advance(300);
      store.onAppBackground();
      env.setCoreStatus({ phase: 'authorized', ipv4: '100.64.0.5', hostname: 'ymesh-test',
        tailnet: 'tailnet.test.ts.net', loginName: 'alice@example.test', displayName: 'Alice',
        selfNode: selfNodeFixture(), cached: false, updatedAtMs: env.clock.now, heartbeatMs: env.clock.now });
      const beforeStart = env.vpn.startCalls.length;
      await env.advance(500);
      equal(store.getSnapshot().loginStage, 1, 'browser stage retained in background');
      equal(env.vpn.startCalls.length, beforeStart, 'no VPN start while browser foreground');
      equal(env.commandsOf('connect').length, 0, 'no VPN connection command');
      store.onAppForeground();
      await env.flush();
      await env.advance(600);
      equal(store.getSnapshot().loginStage, 2, 'signed in after return');
      equal(store.getSnapshot().connection, 2, 'first connection confirmed');
      equal(env.commandsOf('connect').length, 1, 'only one initial connect');
    }
  },
  {
    name: '首次授权交接中再次退后台：首次连接等待回前台，网络事件不能抢先启动',
    fn: async () => {
      const env = freshEnvWithHost();
      const store = await bootSignedIn(env);
      installAcceptConnect(env);
      const stop = new Deferred();
      env.core.stopAndWaitHook = () => stop.promise;
      store.startBrowserAuth();
      await env.flush();
      env.setCoreStatus({ phase: 'authorized', ipv4: '100.64.0.5', hostname: 'ymesh-test',
        tailnet: 'tailnet.test.ts.net', loginName: 'alice@example.test', displayName: 'Alice',
        selfNode: selfNodeFixture(), cached: false, updatedAtMs: env.clock.now, heartbeatMs: env.clock.now });
      await env.advance(300);
      store.onAppBackground();
      stop.resolve(true);
      await env.flush();
      equal(store.getSnapshot().loginStage, 2, 'identity persisted');
      equal(store.getSnapshot().connection, 0, 'waits disconnected');
      equal(env.commandsOf('connect').length, 0, 'no background connect');
      env.emitNetworkEvent('netAvailable');
      await env.advance(1500);
      equal(env.commandsOf('connect').length, 0, 'network event cannot trigger first connect');
      store.onAppForeground();
      await env.flush();
      await env.advance(600);
      equal(store.getSnapshot().connection, 2, 'connect on foreground');
      equal(env.commandsOf('connect').length, 1, 'no duplicate connect');
    }
  },
  {
    name: '系统 VPN 启动 Promise 一直不返回时退出 Connecting，迟到授权不挂载',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.connectFails = true;
      const held = new Deferred();
      env.vpn.startImpl = () => held.promise;
      store.setConnected(true);
      await env.flush();
      equal(store.getSnapshot().connection, 1, 'waiting for VPN startup');
      await env.advance(31000);
      equal(store.getSnapshot().connection, 0, 'no indefinite connecting');
      equal(store.getSnapshot().connectionError, 'vpn_failed', 'startup failure surfaced');
      equal(store.desiredConnected, false, 'no automatic prompt retry');
      held.resolve('ok');
      await env.flush();
      await env.advance(500);
      equal(store.getSnapshot().connection, 0, 'late start cannot change connection state');
      equal(env.commandsOf('connect').length, 0, 'late authorization cannot trigger mount');
    }
  },
  {
    name: '05 首次浏览器登录后断线：desiredConnected 生效并按退避自动重连',
    fn: async () => {
      const env = freshEnvWithHost();
      const store = await bootSignedIn(env);
      await browserLogin(env, store);
      const snap1 = store.getSnapshot();
      equal(snap1.loginStage, 2, 'signed in');
      equal(snap1.connection, 2, 'connected');
      equal(snap1.account.loginMethod, 'browser', 'browser login method');
      check(env.core.loginStarts.length === 1 && env.core.loginStarts[0].authKey === '', 'browser login used empty auth key');
      equal(store.desiredConnected, true, 'connection intent set after login');
      const firstOp = store.activeOpId;
      env.setFileStatus(Object.assign({}, confirmStatus(env, firstOp), {
        phase: 'error',
        error: 'network|interface down',
        attached: false
      }));
      await env.advance(300);
      equal(store.getSnapshot().connection, 0, 'disconnected after core error');
      equal(store.getSnapshot().connectionError, 'network', 'network error surfaced');
      check(store.retryTimer >= 0, 'retry scheduled');
      equal(store.retryAttempt, 1, 'first retry budget used');
      await env.advance(2600);
      const connects = env.commandsOf('connect');
      equal(connects.length, 2, 'reconnected after backoff');
      equal(store.getSnapshot().connection, 2, 'connected again');
      check(connects[1].opId !== firstOp, 'reconnect uses new operation id');
      equal(store.retryAttempt, 0, 'successful confirm resets retry budget');
    }
  },
  {
    name: '05 重连预算：网络事件不重置退避且重复事件只触发一次重试',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      store.setAutoReconnect(true);
      await env.flush();
      equal(store.getSnapshot().autoReconnect, true, 'auto reconnect enabled');
      const firstOp = store.activeOpId;
      let connects = 0;
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
          connects++;
          if (connects === 1) return 'ERR:network';
          const parts = entry.command.split(' ');
          env.setFileStatus(confirmStatus(env, entry.opId, { ipv4: parts[1] }));
          return 'OK';
        }
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      env.setFileStatus(Object.assign({}, confirmStatus(env, firstOp), {
        phase: 'error',
        error: 'network|down',
        attached: false
      }));
      await env.advance(300);
      equal(store.getSnapshot().connection, 0, 'lost connection');
      equal(store.retryAttempt, 1, 'first backoff scheduled');
      env.emitNetworkEvent('netAvailable');
      env.emitNetworkEvent('netCapabilitiesChange');
      await env.advance(1000);
      check(connects >= 1, 'network event triggered reconnect attempt');
      equal(store.getSnapshot().connection, 0, 'attempt failed remains disconnected');
      equal(store.retryAttempt, 2, 'network reconnect did not reset retry budget');
      const retryTimer = store.retryTimer;
      check(retryTimer >= 0, 'second backoff scheduled');
      await env.advance(3000);
      equal(env.commandsOf('connect').length, 2, 'no duplicate reconnect before 5s backoff');
      await env.advance(2500);
      equal(store.getSnapshot().connection, 2, 'third attempt connected');
    }
  },
  {
    name: '05 手动断开后回前台与切网不自动重连；关闭自动重连不切断现有连接',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      const connectCount = env.commandsOf('connect').length;
      store.setAutoReconnect(true);
      await env.flush();
      equal(store.getSnapshot().connection, 2, 'still connected after enabling autoReconnect');
      store.setAutoReconnect(false);
      await env.flush();
      equal(store.getSnapshot().connection, 2, 'disabling autoReconnect does not disconnect');
      equal(store.getSnapshot().autoReconnect, false, 'preference reflected');
      store.setConnected(false);
      await env.flush();
      equal(store.getSnapshot().connection, 0, 'manual disconnect confirmed');
      equal(store.desiredConnected, false, 'intent cleared on manual disconnect');
      equal(store.retryTimer, -1, 'no retry after manual disconnect');
      store.onAppForeground();
      await env.flush();
      env.emitNetworkEvent('netAvailable');
      await env.advance(2000);
      equal(store.getSnapshot().connection, 0, 'foreground/network must not reconnect');
      equal(env.commandsOf('connect').length, connectCount, 'no connect issued after manual disconnect');
      // 手动连接在 autoReconnect 关闭时仍应工作。
      installAcceptConnect(env);
      store.setConnected(true);
      await env.flush();
      await env.advance(300);
      equal(store.getSnapshot().connection, 2, 'manual connect works with autoReconnect off');
    }
  },
  {
    name: '05 拒绝授权/占用：区分原因、终止意图且不进入重试',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.connectFails = true;
      env.vpn.startImpl = () => 'denied';
      store.setConnected(true);
      await env.flush();
      equal(store.getSnapshot().connection, 0, 'denied leaves disconnected');
      equal(store.getSnapshot().connectionError, 'vpn_denied', 'denied surfaced');
      equal(store.desiredConnected, false, 'desired intent cleared on denied');
      equal(store.retryTimer, -1, 'no retry after denied');
      const startCount = env.vpn.startCalls.length;
      await env.advance(10000);
      equal(env.commandsOf('connect').length, 0, 'no connect command after denied');
      equal(env.vpn.startCalls.length, startCount, 'no retry start after denied');

      const env2 = makeSignedInEnv();
      const store2 = await bootSignedIn(env2);
      env2.rpc.connectFails = true;
      env2.vpn.startImpl = () => 'occupied';
      store2.setConnected(true);
      await env2.flush();
      equal(store2.getSnapshot().connectionError, 'vpn_occupied', 'occupied surfaced');
      equal(store2.retryTimer, -1, 'no retry after occupied');
      equal(store2.desiredConnected, false, 'intent cleared on occupied');

      const env3 = makeSignedInEnv();
      const store3 = await bootSignedIn(env3);
      env3.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) return 'ERR:denied';
        if (entry.command === 'disconnect') return 'OK';
        return 'OK';
      };
      store3.setConnected(true);
      await env3.flush();
      equal(store3.getSnapshot().connectionError, 'vpn_denied', 'extension denied mapped');
      equal(store3.retryTimer, -1, 'extension denied does not retry');
      await env3.advance(10000);
      equal(env3.commandsOf('connect').length, 1, 'extension denied not retried');
    }
  },
  {
    name: '05 auth key 登录：授权后交接并连接，不写入日志/偏好，拒绝与清理挂起路径有确定结果',
    fn: async () => {
      const env = freshEnvWithHost();
      const store = await bootSignedIn(env);
      installAcceptConnect(env);
      const key = 'tskey-auth-testkey123456';
      const pending = store.signInWithAuthKey(key);
      await env.flush();
      equal(env.core.loginStarts.length, 1, 'UI core login started');
      equal(env.core.loginStarts[0].authKey, key, 'auth key handed to NAPI');
      env.setCoreStatus({
        phase: 'authorized',
        ipv4: '100.64.0.5',
        hostname: 'ymesh-test',
        tailnet: 'tailnet.test.ts.net',
        loginName: 'alice@example.test',
        displayName: 'Alice',
        avatarUrl: '',
        selfNode: selfNodeFixture(),
        cached: false,
        updatedAtMs: env.clock.now,
        heartbeatMs: env.clock.now
      });
      await env.advance(400);
      await env.flush();
      await env.advance(300);
      await env.flush();
      const outcome = await pending;
      equal(outcome.ok, true, 'authkey login succeeds');
      const snap = store.getSnapshot();
      equal(snap.loginStage, 2, 'signed in');
      equal(snap.connection, 2, 'connected');
      equal(snap.account.loginMethod, 'authkey', 'authkey method recorded');
      check(!env.logText().includes(key), 'auth key not logged');
      for (const value of env.prefs.data.values()) {
        check(!String(value).includes(key), 'auth key not written to prefs');
      }

      const env2 = freshEnvWithHost();
      const store2 = await bootSignedIn(env2);
      const pending2 = store2.signInWithAuthKey('tskey-auth-rejectkey');
      await env2.flush();
      env2.setCoreStatus({ phase: 'error', error: 'authkey_rejected|bad key' });
      await env2.advance(400);
      const outcome2 = await pending2;
      equal(outcome2.ok, false, 'rejected reported');
      equal(outcome2.message, 'rejected', 'rejected reason');
      equal(store2.getSnapshot().loginStage, 0, 'stays signed out');
      check(env2.core.stopAndWaitCalls >= 1, 'core stopped after rejection');
      equal(env2.commandsOf('connect').length, 0, 'no connect after rejection');

      const env3 = freshEnvWithHost();
      env3.setPref('cleanup_pending', true);
      const store3 = await bootSignedIn(env3);
      equal(store3.getSnapshot().cleanupPending, true, 'cleanup pending loaded');
      equal(store3.getSnapshot().loginError, 'cleanup_pending', 'cleanup error shown');
      const startsBefore = env3.core.loginStarts.length;
      store3.startBrowserAuth();
      equal(store3.getSnapshot().loginError, 'cleanup_pending', 'browser login blocked');
      const blocked = await store3.signInWithAuthKey('tskey-auth-something');
      equal(blocked.message, 'cleanup_pending', 'authkey login blocked');
      equal(env3.core.loginStarts.length, startsBefore, 'no core start while cleanup pending');

      const env4 = freshEnvWithHost();
      const store4 = await bootSignedIn(env4);
      equal((await store4.signInWithAuthKey('')).message, 'empty', 'empty key rejected');
      equal((await store4.signInWithAuthKey('not-a-key')).message, 'format', 'format rejected');
      equal(env4.core.loginStarts.length, 0, 'no core start for bad format');
    }
  },
  {
    name: '05 授权链接：严格解析官方 HTTPS，打开失败可重试，取消或无效链接不沿用',
    fn: async () => {
      const env = createEnv();
      const auth = env.load('entry/src/main/ets/common/AuthUrl.ets');
      const good = auth.parseAuthUrl('https://Login.Tailscale.com/a/abc?state=1');
      check(good !== null, 'official link accepted');
      equal(good.host, 'login.tailscale.com', 'host normalized');
      check(good.url.startsWith('https://login.tailscale.com/a/abc'), 'url normalized');
      equal(auth.parseAuthUrl('http://login.tailscale.com/a/1'), null, 'http rejected');
      equal(auth.parseAuthUrl('https://evil.example/a/1'), null, 'non-official host rejected');
      equal(auth.parseAuthUrl('https://login.tailscale.com:8443/a/1'), null, 'custom port rejected');
      equal(auth.parseAuthUrl('https://user:pass@login.tailscale.com/a/1'), null, 'credentials rejected');
      equal(auth.parseAuthUrl('https://login.tailscale.com/a/1\nnext'), null, 'newline rejected');
      equal(auth.parseAuthUrl('not a url'), null, 'garbage rejected');
      equal(auth.parseAuthUrl(''), null, 'empty rejected');

      const env2 = freshEnvWithHost();
      const store = await bootSignedIn(env2);
      env2.setPref('tun_hostname', 'ymesh-test');
      store.startBrowserAuth();
      await env2.flush();
      env2.setCoreStatus({ phase: 'authorizing', authUrl: 'https://evil.example/x', updatedAtMs: env2.clock.now, heartbeatMs: env2.clock.now });
      await env2.advance(300);
      equal(store.getSnapshot().authUrl, '', 'invalid auth url not displayed');
      equal(store.getSnapshot().loginError, 'invalid_url', 'invalid url error shown');
      equal(env2.openedLinks.length, 0, 'invalid url never opened');
      env2.setCoreStatus({ phase: 'authorizing', authUrl: 'https://login.tailscale.com/a/good', updatedAtMs: env2.clock.now, heartbeatMs: env2.clock.now });
      await env2.advance(300);
      equal(store.getSnapshot().authUrl, 'https://login.tailscale.com/a/good', 'official url displayed');
      equal(env2.openedLinks[0], 'https://login.tailscale.com/a/good', 'displayed and opened same url');
      equal(store.getSnapshot().loginError, '', 'invalid error cleared');

      const env3 = freshEnvWithHost();
      const store3 = await bootSignedIn(env3);
      env3.linkFail = true;
      store3.startBrowserAuth();
      await env3.flush();
      env3.setCoreStatus({ phase: 'authorizing', authUrl: 'https://login.tailscale.com/a/retry', updatedAtMs: env3.clock.now, heartbeatMs: env3.clock.now });
      await env3.advance(300);
      equal(store3.getSnapshot().loginError, 'open_link', 'open link failure surfaced');
      env3.linkFail = false;
      equal(await store3.openAuthExternally(), true, 'external reopen succeeds');
      equal(env3.openedLinks[0], 'https://login.tailscale.com/a/retry', 'reopened official url');
      equal(store3.getSnapshot().loginError, '', 'open failure cleared after retry');
    }
  },
  {
    name: '05 浏览器授权：取消后丢弃迟到授权；等待超过总期限超时退出',
    fn: async () => {
      const env = freshEnvWithHost();
      const store = await bootSignedIn(env);
      installAcceptConnect(env);
      store.startBrowserAuth();
      await env.flush();
      env.setCoreStatus({ phase: 'authorizing', authUrl: 'https://login.tailscale.com/a/cancel', updatedAtMs: env.clock.now, heartbeatMs: env.clock.now });
      await env.advance(300);
      equal(store.getSnapshot().loginStage, 1, 'awaiting browser');
      store.cancelBrowserAuth();
      equal(store.getSnapshot().loginStage, 0, 'cancelled signed out');
      equal(store.getSnapshot().authUrl, '', 'auth url cleared');
      check(env.core.stopAndWaitCalls >= 1, 'core stopped on cancel');
      env.setCoreStatus({
        phase: 'authorized',
        ipv4: '100.64.0.5',
        hostname: 'ymesh-test',
        tailnet: 'tailnet.test.ts.net',
        loginName: 'alice@example.test',
        displayName: 'Alice',
        cached: false,
        updatedAtMs: env.clock.now,
        heartbeatMs: env.clock.now
      });
      await env.advance(1000);
      equal(store.getSnapshot().loginStage, 0, 'late authorization discarded');
      equal(env.commandsOf('connect').length, 0, 'no connect after cancel');

      const env2 = freshEnvWithHost();
      const store2 = await bootSignedIn(env2);
      store2.startBrowserAuth();
      await env2.flush();
      env2.setCoreStatus({ phase: 'authorizing', authUrl: 'https://login.tailscale.com/a/slow', updatedAtMs: env2.clock.now, heartbeatMs: env2.clock.now });
      await env2.advance(10 * 60 * 1000 + 500);
      equal(store2.getSnapshot().loginStage, 0, 'timed out to signed out');
      equal(store2.getSnapshot().loginError, 'timeout', 'timeout surfaced');
      check(env2.core.stopAndWaitCalls >= 1, 'core stopped on timeout');
    }
  },
  {
    name: '05 授权观察：注册后在连接结束/取消时注销，拒绝回调终止本轮连接',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      equal(env.vpn.observers.length >= 1, true, 'observer registered during connect');
      equal(env.vpn.observers[0].offCalls, 1, 'observer disposed after connect ends');

      const env2 = makeSignedInEnv();
      const store2 = await bootSignedIn(env2);
      env2.rpc.auto = (entry) => {
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      store2.setConnected(true);
      await env2.flush();
      equal(env2.vpn.observers.length, 1, 'observer registered for stalled connect');
      equal(env2.vpn.observers[0].offCalls, undefined, 'observer active while connecting');
      env2.vpn.observers[0].callback(false);
      await env2.advance(26000);
      equal(store2.getSnapshot().connection, 0, 'denied callback ends connect as disconnected');
      equal(store2.getSnapshot().connectionError, 'vpn_denied', 'denied error surfaced from callback');
      equal(store2.retryTimer, -1, 'denied callback does not retry');
      equal(env2.vpn.observers[0].offCalls, 1, 'observer disposed after failure');
      equal(env2.commandsOf('disconnect').length, 1, 'cleanup attempted after in-flight connect');

      const env3 = makeSignedInEnv();
      const store3 = await bootSignedIn(env3);
      env3.vpn.observerCreateResult = 'throw';
      await connectStore(env3, store3);
      equal(store3.getSnapshot().connection, 2, 'connect works without observer API');
    }
  }
];
