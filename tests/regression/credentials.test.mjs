import {
  createEnv,
  makeSignedInEnv,
  bootSignedIn,
  connectStore,
  confirmStatus,
  check,
  equal
} from './harness.mjs';

const ACCOUNT_KEY = 'alice@example.test|tailnet.test.ts.net';

function prefsValues(env) {
  return Array.from(env.prefs.data.values()).map((value) => String(value));
}

function expectNoSecretLeak(env, secrets, label) {
  for (const secret of secrets) {
    for (const value of prefsValues(env)) {
      check(!value.includes(secret), label + ': preference leaked secret');
    }
    const logs = env.logText();
    check(!logs.includes(secret), label + ': log leaked secret');
  }
}

function expectNoLogLeak(env, secrets, label) {
  for (const secret of secrets) {
    check(!env.logText().includes(secret), label + ': log leaked secret');
  }
}

async function connectedVerified(options = {}) {
  const env = options.env || makeSignedInEnv(options);
  const store = await bootSignedIn(env);
  await connectStore(env, store, options);
  await env.flush();
  return { env, store };
}

export const tests = [
  {
    name: '07 SecureStore：读取区分不存在/失败，保存写后核验，删除核验幂等',
    fn: async () => {
      const env = createEnv();
      const secure = env.load('entry/src/main/ets/common/SecureStore.ets');
      let res = await secure.loadApiSecret();
      equal(res.status, 'not_found', 'missing asset reported not_found');
      env.asset.notFoundViaThrow = true;
      res = await secure.loadApiSecret();
      equal(res.status, 'not_found', '24000002 treated as not_found');
      env.asset.failLoadCode = 999;
      res = await secure.loadApiSecret();
      equal(res.status, 'error', 'other asset error distinguished');
      env.asset.failLoadCode = null;
      env.asset.notFoundViaThrow = false;
      env.asset.failAdd = 888;
      equal(await secure.saveApiSecret('secret-x'), false, 'save failure reported');
      env.asset.failAdd = null;
      env.asset.queryHook = () => {
        throw Object.assign(new Error('verify read failed'), { code: 999 });
      };
      equal(await secure.saveApiSecret('secret-x'), false, 'read-back verification failure reported');
      env.asset.queryHook = null;
      env.asset.store.clear();
      equal(await secure.saveApiSecret('secret-x'), true, 'save succeeded and verified');
      equal(env.asset.store.get('ymesh_api_client_secret').length > 0, true, 'stored in asset only');
      res = await secure.loadApiSecret();
      equal(res.status, 'ok', 'load ok');
      equal(res.secret, 'secret-x', 'secret roundtrip');
      env.asset.failRemove = 777;
      equal(await secure.removeApiSecret(), false, 'remove failure reported');
      env.asset.failRemove = null;
      equal(await secure.removeApiSecret(), true, 'remove succeeds and verified');
      equal((await secure.loadApiSecret()).status, 'not_found', 'secret gone after remove');
      equal(await secure.removeApiSecret(), true, 'missing remove is idempotent success');
    }
  },
  {
    name: '07 迁移：旧明文仅在写入资产库并核实清理后启用，启用需账户验证',
    fn: async () => {
      const env = makeSignedInEnv();
      env.setPref('api_client_id', 'cid-old');
      env.setPref('api_binding', ACCOUNT_KEY);
      env.setPref('api_client_secret', 'legacy-secret');
      const store = await bootSignedIn(env);
      equal(env.asset.addCalls.length, 1, 'legacy secret migrated to asset');
      equal(env.asset.store.get('ymesh_api_client_secret') instanceof Uint8Array, true, 'asset has secret bytes');
      equal(env.prefs.data.get('api_client_secret'), '', 'legacy plaintext cleared after verification');
      equal(store.getSnapshot().apiStored, true, 'credential marked stored');
      equal(store.getSnapshot().apiConfigured, false, 'not enabled before account verification');
      expectNoSecretLeak(env, ['legacy-secret'], 'migration');
      await connectStore(env, store);
      await env.flush();
      equal(store.getSnapshot().apiConfigured, true, 'enabled after verified account matches binding');
      equal(store.getSnapshot().apiIssue, '', 'no binding issue for matching account');
    }
  },
  {
    name: '07 迁移：资产库旧值冲突时不覆盖不启用且保留旧明文待处理',
    fn: async () => {
      const env = makeSignedInEnv();
      env.asset.store.set('ymesh_api_client_secret', new Uint8Array(Buffer.from('asset-other', 'utf8')));
      env.setPref('api_client_id', 'cid-old');
      env.setPref('api_binding', ACCOUNT_KEY);
      env.setPref('api_client_secret', 'legacy-secret');
      const store = await bootSignedIn(env);
      equal(env.asset.addCalls.length, 0, 'conflict must not overwrite asset');
      equal(Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8'), 'asset-other', 'asset preserved');
      equal(env.prefs.data.get('api_client_secret'), 'legacy-secret', 'legacy plaintext retained for user decision');
      equal(store.getSnapshot().apiIssue, 'migration_conflict', 'conflict surfaced');
      equal(store.getSnapshot().apiStored, true, 'stored flag shown');
      equal(store.getSnapshot().apiConfigured, false, 'not auto-enabled');
      equal(store.apiClientSecret, '', 'conflicting secret not loaded into memory');
      expectNoLogLeak(env, ['legacy-secret', 'asset-other'], 'conflict');
      check(!prefsValues(env).some((v) => v.includes('asset-other')), 'asset-only secret not written to prefs');
    }
  },
  {
    name: '07 迁移：保存失败或旧明文清理失败均返回迁移失败且不启用',
    fn: async () => {
      const env = makeSignedInEnv();
      env.setPref('api_client_id', 'cid-old');
      env.setPref('api_binding', ACCOUNT_KEY);
      env.setPref('api_client_secret', 'legacy-secret');
      env.asset.failAdd = 999;
      const store = await bootSignedIn(env);
      equal(store.getSnapshot().apiIssue, 'migration_failed', 'save failure flagged');
      equal(store.getSnapshot().apiConfigured, false, 'not enabled');
      equal(store.getSnapshot().apiStored, true, 'still stored flag');
      equal(store.apiClientSecret, '', 'secret not loaded');
      equal(env.prefs.data.get('api_client_secret'), 'legacy-secret', 'legacy preserved on failure');
      expectNoLogLeak(env, ['legacy-secret'], 'migration save failure');

      const env2 = makeSignedInEnv();
      env2.setPref('api_client_id', 'cid-old');
      env2.setPref('api_binding', ACCOUNT_KEY);
      env2.setPref('api_client_secret', 'legacy-secret');
      env2.prefs.failFlush = 1;
      const store2 = await bootSignedIn(env2);
      equal(store2.getSnapshot().apiIssue, 'migration_failed', 'flush failure flagged');
      equal(store2.getSnapshot().apiConfigured, false, 'not enabled when legacy clear unconfirmed');
      equal(store2.apiClientSecret, '', 'secret not loaded when plaintext clear unconfirmed');
      check(env2.prefs.putCalls.some((c) => c.key === 'api_client_secret' && c.value === ''), 'attempted legacy clear');
    }
  },
  {
    name: '07 凭据保存：未验证/未登录/不完整/失败均不改配置，失败不写明文偏好并回滚',
    fn: async () => {
      const env0 = makeSignedInEnv();
      const store0 = await bootSignedIn(env0);
      env0.asset.addCalls.length = 0;
      equal(await store0.setApiCredentials('cid-1', 'secret-1'), 'not_verified', 'requires verified account');
      equal(env0.asset.addCalls.length, 0, 'not verified makes no write');
      equal(await store0.setApiCredentials(' ', ' '), 'incomplete', 'incomplete rejected');

      const envSignedOut = createEnv();
      const storeOut = await bootSignedIn(envSignedOut);
      equal(await storeOut.setApiCredentials('cid-1', 'secret-1'), 'not_signed_in', 'signed out rejected');

      const { env, store } = await connectedVerified();
      equal(await store.setApiCredentials('cid-a', 'secret-a'), 'ok', 'first save succeeds');
      equal(store.getSnapshot().apiConfigured, true, 'configured after save');
      equal(env.prefs.data.get('api_client_id'), 'cid-a', 'client id saved');
      equal(env.prefs.data.get('api_binding'), ACCOUNT_KEY, 'binding saved');
      check(!prefsValues(env).some((v) => v.includes('secret-a')), 'secret never written to prefs');
      expectNoSecretLeak(env, ['secret-a'], 'save success');

      env.asset.failAdd = 999;
      const failedAdd = await store.setApiCredentials('cid-b', 'secret-b');
      equal(failedAdd, 'failed', 'asset write failure reported');
      equal(store.getSnapshot().apiConfigured, true, 'old verified config kept');
      equal(env.prefs.data.get('api_client_id'), 'cid-a', 'client id unchanged after asset failure');
      equal(store.apiClientSecret, 'secret-a', 'memory secret unchanged after asset failure');
      check(!env.asset.store.get('ymesh_api_client_secret') || Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8') === 'secret-a', 'asset keeps old secret');
      expectNoSecretLeak(env, ['secret-b'], 'asset save failure');
      env.asset.failAdd = null;

      env.prefs.failPutKeys.add('api_binding');
      const failedPref = await store.setApiCredentials('cid-b', 'secret-b');
      equal(failedPref, 'failed', 'preference failure reported');
      equal(env.prefs.data.get('api_client_id'), 'cid-a', 'client id rolled back/unchanged');
      equal(env.prefs.data.get('api_binding'), ACCOUNT_KEY, 'binding unchanged');
      equal(Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8'), 'secret-a', 'asset rolled back to old secret');
      equal(store.getSnapshot().apiConfigured, true, 'old config stays verified');
      equal(store.apiClientSecret, 'secret-a', 'memory secret still old');
      expectNoSecretLeak(env, ['secret-b'], 'pref failure rollback');
      env.prefs.failPutKeys.delete('api_binding');

      env.prefs.failPutKeys.add('api_client_secret');
      env.setPref('api_client_secret', 'legacy-left');
      const failedLegacy = await store.setApiCredentials('cid-c', 'secret-c');
      equal(failedLegacy, 'failed', 'legacy plaintext clear failure reported');
      equal(store.getSnapshot().apiConfigured, true, 'old config kept when legacy clear fails');
      equal(env.prefs.data.get('api_client_secret'), 'legacy-left', 'legacy plaintext still present after failure');
      equal(Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8'), 'secret-a', 'asset rolled back after legacy clear failure');
      expectNoSecretLeak(env, ['secret-c'], 'legacy clear rollback');
      env.prefs.failPutKeys.delete('api_client_secret');
    }
  },
  {
    name: '07 凭据清除：删除失败或偏好清除未确认不显示已清除，确认后才清除',
    fn: async () => {
      const { env, store } = await connectedVerified();
      equal(await store.setApiCredentials('cid-a', 'secret-a'), 'ok', 'setup credentials');
      env.asset.failRemove = 999;
      equal(await store.clearApiCredentials(), false, 'asset remove failure reported');
      equal(store.getSnapshot().apiConfigured, true, 'still configured after failed clear');
      equal(store.getSnapshot().apiStored, true, 'still stored after failed clear');
      env.asset.failRemove = null;

      env.prefs.failPutKeys.add('api_client_id');
      equal(await store.clearApiCredentials(), false, 'pref clear failure reported');
      equal(store.getSnapshot().apiConfigured, false, 'usage revoked when asset cleared');
      equal(store.getSnapshot().apiIssue, 'clear_failed', 'clear failure surfaced');
      equal(store.getSnapshot().apiStored, true, 'stored flag reflects remaining prefs');
      env.prefs.failPutKeys.delete('api_client_id');

      equal(await store.clearApiCredentials(), true, 'retry clear succeeds');
      equal(store.getSnapshot().apiConfigured, false, 'cleared configured');
      equal(store.getSnapshot().apiStored, false, 'cleared stored flag');
      equal(store.getSnapshot().apiIssue, '', 'issue cleared');
      equal(env.prefs.data.get('api_client_id'), '', 'client id cleared');
      equal(env.prefs.data.get('api_binding'), '', 'binding cleared');
      equal(env.asset.store.has('ymesh_api_client_secret'), false, 'asset secret removed');
    }
  },
  {
    name: '07 跨账户：A 退出保留存储但解除使用权，B 登录不继承 A 的凭据',
    fn: async () => {
      const { env, store } = await connectedVerified();
      equal(await store.setApiCredentials('cid-a', 'secret-a'), 'ok', 'A credentials saved');
      env.rpc.auto = (entry) => {
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'connect ' || entry.command.startsWith('connect ')) {
          const parts = entry.command.split(' ');
          env.setFileStatus(confirmStatus(env, entry.opId, {
            ipv4: parts[1],
            loginName: 'bob@example.test',
            displayName: 'Bob',
            tailnet: 'other.tailnet.ts.net'
          }));
          return 'OK';
        }
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      // A 退出（保留凭据存储）
      env.core.logoutResult = 1;
      const out = await store.signOut();
      equal(out, true, 'A signed out');
      equal(store.apiClientSecret, '', 'A session usage revoked');
      equal(store.getSnapshot().apiStored, true, 'stored credentials retained for A');
      equal(env.asset.store.has('ymesh_api_client_secret'), true, 'asset retained after sign out');

      // B 浏览器登录
      store.startBrowserAuth();
      await env.flush();
      env.setCoreStatus({
        phase: 'authorized',
        ipv4: '100.64.0.9',
        hostname: 'ymesh-test',
        loginName: 'bob@example.test',
        displayName: 'Bob',
        tailnet: 'other.tailnet.ts.net',
        profileVerified: true,
        selfNode: {id:'second-node', ipv4:'100.64.0.9', tailnet:'other.tailnet.ts.net'},
        cached: false,
        updatedAtMs: env.clock.now,
        heartbeatMs: env.clock.now
      });
      await env.advance(300);
      await env.flush();
      await env.advance(300);
      await env.flush();
      const snap = store.getSnapshot();
      equal(snap.loginStage, 2, 'B signed in');
      equal(snap.account.loginName, 'bob@example.test', 'B account');
      equal(snap.apiConfigured, false, 'B must not inherit A configuration');
      equal(snap.apiIssue, 'binding_required', 'B prompted to rebind');
      equal(snap.apiStored, true, 'stored flag remains to allow clear/rebind');
      const deletion = await store.deleteDevice('peer-offline');
      equal(deletion, 'binding_required', 'B cannot use A credentials for API');
      equal(env.http.requests.length, 0, 'no API request with mismatched credentials');
      expectNoSecretLeak(env, ['secret-a'], 'B login');

      equal(await store.setApiCredentials('cid-b', 'secret-b'), 'ok', 'B can rebind explicitly');
      equal(env.prefs.data.get('api_binding'), 'bob@example.test|other.tailnet.ts.net', 'binding now belongs to B');
      equal(Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8'), 'secret-b', 'secret replaced by B');
      expectNoSecretLeak(env, ['secret-b'], 'B rebind');
    }
  },
  {
    name: '07 归属：仅有主机名和网络名不能证明账号归属，保存返回未验证',
    fn: async () => {
      const env = makeSignedInEnv();
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
          env.setFileStatus(confirmStatus(env, entry.opId, { loginName: '', hostname: 'ymesh-test' }));
        }
        return 'OK';
      };
      const store = await bootSignedIn(env);
      store.setConnected(true);
      await env.flush();
      await env.advance(300);
      const result = await store.setApiCredentials('cid-test', 'secret-test');
      equal(result, 'not_verified', 'hostname and tailnet must not verify account');
      equal(store.getSnapshot().apiConfigured, false, 'credentials not enabled');
      equal(env.asset.addCalls.length, 0, 'no credential written without verified account');
    }
  },
  {
    name: '07 资产读取失败：更换凭据不得覆盖或破坏旧资产',
    fn: async () => {
      const { env, store } = await connectedVerified();
      equal(await store.setApiCredentials('cid-a', 'synthetic-a'), 'ok', 'initial credential saved');
      const before = new Map(env.asset.store);
      env.asset.failLoadCode = 999;
      const result = await store.setApiCredentials('cid-b', 'synthetic-b');
      equal(result, 'failed', 'read failure reported as failed');
      equal(env.asset.store.size, before.size, 'asset count unchanged');
      for (const [key, value] of before) {
        check(env.asset.store.has(key), 'asset key retained');
        check(Buffer.from(env.asset.store.get(key)).equals(Buffer.from(value)), 'asset bytes unchanged');
      }
      equal(store.getSnapshot().apiConfigured, true, 'old verified config retained');
      equal(store.apiClientSecret, 'synthetic-a', 'memory secret unchanged');
      equal(env.prefs.data.get('api_client_id'), 'cid-a', 'client id unchanged');
      env.asset.failLoadCode = null;
    }
  },
  {
    name: '07 写后校验异常：回滚旧密钥并保留旧配置，恢复后重试可重新启用',
    fn: async () => {
      const { env, store } = await connectedVerified();
      equal(await store.setApiCredentials('cid-a', 'secret-a'), 'ok', 'initial credential saved');
      let queries = 0;
      env.asset.queryHook = () => {
        queries++;
        if (queries === 3) {
          throw Object.assign(new Error('verify failed'), { code: 999 });
        }
      };
      const failed = await store.setApiCredentials('cid-b', 'secret-b');
      equal(failed, 'failed', 'write-back verification failure reported');
      equal(store.getSnapshot().apiConfigured, true, 'old configuration stays enabled');
      equal(store.apiClientSecret, 'secret-a', 'memory keeps old secret');
      equal(env.prefs.data.get('api_client_id'), 'cid-a', 'client id unchanged after verification failure');
      equal(Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8'), 'secret-a',
        'asset rolled back to old secret');
      expectNoSecretLeak(env, ['secret-b'], 'verify rollback');
      env.asset.queryHook = null;
      equal(await store.setApiCredentials('cid-b', 'secret-b'), 'ok', 'retry succeeds after asset recovers');
      equal(store.getSnapshot().apiConfigured, true, 'new credential enabled on retry');
      equal(env.prefs.data.get('api_client_id'), 'cid-b', 'client id updated after retry');
      equal(Buffer.from(env.asset.store.get('ymesh_api_client_secret')).toString('utf8'), 'secret-b',
        'new secret stored after retry');
    }
  },
  {
    name: '07 迟到凭据：保存途中退出，迟到写入不得激活配置且回滚资产',
    fn: async () => {
      const { env, store } = await connectedVerified();
      const gate = env.deferred();
      env.asset.addHook = () => gate.promise;
      const pending = store.setApiCredentials('cid-test', 'synthetic');
      await env.flush();
      check(env.asset.addCalls.length > 0, 'credential write in flight');
      const logout = store.signOut();
      await env.flush();
      gate.resolve();
      const [saved, signedOut] = await Promise.all([pending, logout]);
      equal(signedOut, true, 'signOut completes');
      check(saved !== 'ok', 'late save must not report success');
      equal(store.getSnapshot().apiConfigured, false, 'signed-out snapshot not configured');
      equal(store.getSnapshot().loginStage, 0, 'signed out state');
      equal(store.apiClientSecret, '', 'no secret kept in memory');
      check(!env.asset.store.has('ymesh_api_client_secret'), 'staged write rolled back after logout');
      expectNoSecretLeak(env, ['synthetic'], 'late credential save');
    }
  },
  {
    name: '07 同账号换网络：绑定不匹配要求重新绑定且不发送管理请求',
    fn: async () => {
      const { env, store } = await connectedVerified();
      equal(await store.setApiCredentials('cid-a', 'secret-a'), 'ok', 'credentials saved for first network');
      env.core.logoutResult = 1;
      equal(await store.signOut(), true, 'signed out first account');
      store.startBrowserAuth();
      await env.flush();
      env.setCoreStatus({
        phase: 'authorized',
        ipv4: '100.64.0.9',
        hostname: 'ymesh-test',
        loginName: 'alice@example.test',
        displayName: 'Alice',
        tailnet: 'other.tailnet.ts.net',
        profileVerified: true,
        selfNode: {id:'second-node', ipv4:'100.64.0.9', tailnet:'other.tailnet.ts.net'},
        cached: false,
        updatedAtMs: env.clock.now,
        heartbeatMs: env.clock.now
      });
      await env.advance(300);
      await env.flush();
      await env.advance(300);
      await env.flush();
      const snap = store.getSnapshot();
      equal(snap.loginStage, 2, 'signed in on second network');
      equal(snap.account.tailnet, 'other.tailnet.ts.net', 'network updated');
      equal(snap.apiConfigured, false, 'binding from previous network not reused');
      equal(snap.apiIssue, 'binding_required', 'rebind required');
      equal(await store.deleteDevice('peer-offline'), 'binding_required', 'no API call with mismatched binding');
      equal(env.http.requests.length, 0, 'no management request sent');
      equal(await store.setApiCredentials('cid-b', 'secret-b'), 'ok', 'explicit rebind on new network');
      equal(env.prefs.data.get('api_binding'), 'alice@example.test|other.tailnet.ts.net', 'binding updated to new network');
    }
  }
];
