import {
  createEnv,
  makeSignedInEnv,
  bootSignedIn,
  connectStore,
  confirmStatus,
  check,
  equal
} from './harness.mjs';

function peer(id, hostname, ipv4, status, extra = {}) {
  return Object.assign({
    id,
    hostname,
    dnsName: hostname + '.tailnet.test.ts.net',
    ipv4,
    ipv6: '',
    status,
    lastSeen: '2026-12-19T00:00:00Z',
    keyExpiry: '2027-01-01',
    tailnet: 'tailnet.test.ts.net',
    latencyMs: status === 'online' ? 15 : -1
  }, extra);
}

function basePeers() {
  return [
    peer('peer-online', 'online-peer', '100.64.0.10', 'online'),
    peer('peer-offline', 'offline-peer', '100.64.0.11', 'offline'),
    peer('peer-unknown', 'unknown-peer', '100.64.0.12', 'unknown'),
    peer('bad id', 'bad-peer', '100.64.0.13', 'offline')
  ];
}

function httpCounts(env) {
  let token = 0;
  let del = 0;
  let get = 0;
  for (const req of env.http.requests) {
    if (req.opts.method === 'POST') token++;
    if (req.opts.method === 'DELETE') del++;
    if (req.opts.method === 'GET') get++;
  }
  return { token, del, get };
}

function tokenResponse() {
  return { responseCode: 200, result: JSON.stringify({ access_token: 'access-token-test' }) };
}

function offlineDeviceResponse(deviceId) {
  return {
    responseCode: 200,
    result: JSON.stringify({ id: '123456789', nodeId: deviceId, connectedToControl: false, lastSeen: '2025-12-01T00:00:00Z' })
  };
}

async function setupDeletable(options = {}) {
  const env = options.env || makeSignedInEnv();
  const store = await bootSignedIn(env);
  await connectStore(env, store, { peers: options.peers || basePeers() });
  await env.flush();
  const saved = await store.setApiCredentials('cid-test', 'secret-test');
  equal(saved, 'ok', 'credentials configured for delete tests');
  if (options.httpImpl) {
    env.http.impl = options.httpImpl;
  } else {
    env.http.impl = (url, opts) => {
      if (opts.method === 'POST') return tokenResponse();
      if (opts.method === 'DELETE') return { responseCode: 204, result: '' };
      if (opts.method === 'GET') {
        const targetId = decodeURIComponent(String(url).split('/').pop() || 'peer-offline');
        return offlineDeviceResponse(targetId);
      }
      return { responseCode: 200, result: '{}' };
    };
  }
  // 模拟本次 refresh 完成后的文件发布，和 RPC 受理分开。
  const auto = env.rpc.auto;
  env.rpc.auto = (entry) => {
    if (entry.command === 'refresh') {
      env.clock.now++;
      env.setFileStatus(confirmStatus(env, store.activeOpId, { peers: options.peers || basePeers() }));
    }
    return auto(entry);
  };
  env.http.requests.length = 0;
  return { env, store };
}

function currentOp(store) {
  return store.activeOpId;
}

export const tests = [
  {
    name: '设备管理：重命名使用同一 OAuth scope、稳定 ID、即时进度与写操作互斥',
    fn: async () => {
      let tokenGate;
      let name = 'offline-peer.tailnet.test.ts.net';
      const { env, store } = await setupDeletable({
        httpImpl: (url, opts) => {
          if (url.endsWith('/oauth/token')) {
            tokenGate = env.deferred();
            return tokenGate.promise;
          }
          if (url.endsWith('/name')) {
            equal(opts.method, 'POST', 'rename HTTP method');
            check(url.endsWith('/peer-offline/name'), 'stable ID used');
            const data = JSON.parse(opts.extraData);
            equal(data.name, 'new-device', 'normalized name');
            name = data.name + '.tailnet.test.ts.net';
            return { responseCode: 200, result: '{}' };
          }
          return { responseCode: 200, result: JSON.stringify({ nodeId: 'peer-offline', name }) };
        }
      });
      const seen = [];
      store.subscribe(() => seen.push(store.deviceOperation('peer-offline')));
      equal(await store.renameDevice('peer-offline', '-bad'), 'invalid_name', 'invalid input denied');
      equal(env.http.requests.length, 0, 'invalid name never reaches API');
      const pending = store.renameDevice('peer-offline', 'New-Device');
      await env.flush();
      equal(store.deviceOperation('peer-offline'), 'rename', 'progress visible before token returns');
      equal(await store.deleteDevice('peer-offline'), 'busy', 'delete cannot race rename');
      equal(await store.renameDevice('peer-offline', 'duplicate'), 'busy', 'duplicate rename blocked');
      tokenGate.resolve(tokenResponse());
      equal(await pending, 'ok', 'rename verified against server');
      equal(store.deviceOperation('peer-offline'), '', 'progress cleared');
      equal(store.getSnapshot().devices.find(d => d.id === 'peer-offline').name, 'new-device', 'canonical name visible');
      check(seen.includes('rename') && seen.includes(''), 'listeners notified on both edges');
      check(!env.logText().includes('secret-test'), 'no credential logging');
    }
  },
  {
    name: '设备管理：真实 MagicDNS 名称优先于 OS hostname，未配置不可重命名',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store, { peers: [peer('peer-one','os-host','100.64.0.10','online',
        { dnsName: 'custom-name.tailnet.test.ts.net' })] });
      await env.flush();
      const d = store.getSnapshot().devices.find(d => d.id === 'peer-one');
      equal(d.name, 'custom-name', 'display server machine name');
      equal(await store.renameDevice('peer-one','other'), 'stale', 'missing configured credential blocks write');
    }
  },
  {
    name: '设备管理：凭据变化后中止重命名且释放进度',
    fn: async () => {
      let gate;
      const {env,store} = await setupDeletable({httpImpl: (url, opts) => {
        if (url.endsWith('/oauth/token')) {
          gate = env.deferred();
          return gate.promise;
        }
        throw new Error('unexpected request');
      }});
      const pending = store.renameDevice('peer-offline','new-name');
      await env.flush();
      await store.setApiCredentials('cid-next','secret-next');
      gate.resolve(tokenResponse());
      equal(await pending,'stale','credential revision aborts');
      equal(env.http.requests.length,1,'only token request, no mutation');
      equal(store.deviceOperation('peer-offline'),'','progress cleared');
    }
  },

  {
    name: '08 设备映射：在线/离线/未知三态、稳定 ID 与排序保留，缓存标记与旧缓存兼容',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store, { peers: basePeers() });
      await env.flush();
      const devices = store.getSnapshot().devices;
      const online = devices.find((d) => d.id === 'peer-online');
      const offline = devices.find((d) => d.id === 'peer-offline');
      const unknown = devices.find((d) => d.id === 'peer-unknown');
      const bad = devices.find((d) => d.id === 'bad id');
      const self = devices.find((d) => d.isSelf === true);
      check(online && offline && unknown && bad && self, 'all devices mapped');
      equal(online.presence, 1, 'online presence');
      equal(online.online, true, 'legacy online true only online');
      equal(online.stableId, 'peer-online', 'stable id preserved');
      equal(online.fromCache, false, 'authoritative device not cached');
      equal(offline.presence, 2, 'offline presence');
      equal(offline.online, false, 'offline legacy false');
      equal(unknown.presence, 0, 'unknown presence not offline');
      equal(unknown.online, false, 'unknown legacy false');
      equal(bad.stableId, '', 'unsafe id not treated as stable');
      equal(self.isSelf, true, 'self marked');
      equal(self.ip, '100.64.0.5', 'self ip');
      equal(devices[0].isSelf, true, 'self first');
      const idx = (id) => devices.findIndex((d) => d.id === id);
      check(idx('peer-online') < idx('peer-unknown'), 'online before unknown');
      check(idx('peer-unknown') < idx('peer-offline'), 'unknown before offline');
      equal(store.canDeleteDevice(offline), true, 'fresh authoritative offline deletable');
      equal(store.canDeleteDevice(online), false, 'online not deletable');
      equal(store.canDeleteDevice(unknown), false, 'unknown not deletable');
      equal(store.canDeleteDevice(self), false, 'self not deletable');
      equal(store.canDeleteDevice(bad), false, 'unstable id not deletable');

      const parsed = store.parseCachedDevices(JSON.stringify([
        { id: 'old-online', name: 'Old Online', ip: '100.64.0.20', online: true },
        { id: 'old-false', name: 'Old False', ip: '100.64.0.21', online: false },
        { id: 'new-off', name: 'New Off', ip: '100.64.0.22', presence: 2, stableId: 'stable-new', syncedAt: 123 },
        { id: 'new-unknown', name: 'New Unknown', ip: '100.64.0.23', presence: 0, stableId: 'bad id' }
      ]), 999);
      equal(parsed.length, 4, 'cached entries parsed');
      equal(parsed[0].presence, 1, 'legacy online true maps online');
      equal(parsed[0].fromCache, true, 'cached marked');
      equal(parsed[0].stableId, '', 'missing stable id empty');
      equal(parsed[1].presence, 0, 'legacy online false maps unknown not offline');
      equal(parsed[2].presence, 2, 'explicit offline preserved');
      equal(parsed[2].stableId, 'stable-new', 'cached stable id preserved');
      equal(parsed[2].syncedAt, 999, 'cache timestamp applied');
      equal(parsed[3].stableId, '', 'unsafe cached stable id dropped');
      equal(parsed[3].presence, 0, 'explicit unknown preserved');
      equal(store.parseCachedDevices('not-json', 1).length, 0, 'invalid cache returns empty');
      equal(store.parseCachedDevices(JSON.stringify([{ id: 'x' }, null]), 1).length, 0, 'malformed entries skipped');
    }
  },
  {
    name: '08 缓存设备：可展示但不可删除，旧会话缓存不会授权 DELETE',
    fn: async () => {
      const env = makeSignedInEnv();
      env.setPref('device_cache_owner', 'alice@example.test|tailnet.test.ts.net');
      env.setPref('device_cache_at', env.clock.now - 1000);
      env.setPref('device_cache', JSON.stringify([
        { id: 'cached-off', name: 'Cached Off', ip: '100.64.0.50', presence: 2, stableId: 'cached-off', online: false },
        { id: 'legacy-false', name: 'Legacy False', ip: '100.64.0.51', online: false }
      ]));
      const store = await bootSignedIn(env);
      const snap = store.getSnapshot();
      equal(snap.devices.length, 2, 'cached devices shown');
      check(snap.devices.every((d) => d.fromCache === true), 'all marked from cache');
      const cachedOff = snap.devices.find((d) => d.id === 'cached-off');
      equal(cachedOff.presence, 2, 'cached explicit offline shown');
      const legacy = snap.devices.find((d) => d.id === 'legacy-false');
      equal(legacy.presence, 0, 'legacy false shown as unknown');
      equal(store.canDeleteDevice(cachedOff), false, 'cached device never deletable');
      equal(store.canDeleteDevice(legacy), false, 'legacy cached never deletable');
      const result = await store.deleteDevice('cached-off');
      equal(result, 'no_credentials', 'delete blocked before any HTTP without verified credentials');
      equal(env.http.requests.length, 0, 'no DELETE call for cached devices');
    }
  },
  {
    name: '08 删除前置：在线/未知/本机/临时 ID/消失/陈旧/过期均零 DELETE 调用',
    fn: async () => {
      const { env, store } = await setupDeletable();
      const results = {};
      results.online = await store.deleteDevice('peer-online');
      results.unknown = await store.deleteDevice('peer-unknown');
      results.self = await store.deleteDevice('self-node-1');
      results.bad = await store.deleteDevice('bad id');
      results.missing = await store.deleteDevice('missing-id');
      equal(results.online, 'online', 'online rejected');
      equal(results.unknown, 'unknown', 'unknown rejected');
      equal(results.self, 'self', 'self rejected');
      equal(results.bad, 'stale', 'unstable id rejected');
      equal(results.missing, 'stale', 'missing target rejected');
      equal(env.http.requests.length, 0, 'no HTTP requests for rejected targets');
      equal(httpCounts(env).del, 0, 'zero DELETE calls');

      const active = currentOp(store);
      env.setFileStatus(confirmStatus(env, active, {
        peers: basePeers(),
        stale: true,
        updatedAtMs: env.clock.now,
        heartbeatMs: env.clock.now
      }));
      await env.advance(300);
      equal(store.getSnapshot().connectionStale, true, 'stale connection reflected');
      const staleResult = await store.deleteDevice('peer-offline');
      equal(staleResult, 'stale', 'connection stale blocks delete');
      equal(httpCounts(env).del, 0, 'no DELETE when connection stale');

      const env2 = await setupDeletable();
      env2.store.lastAuthoritativeSyncAt = env2.env.clock.now - 21000;
      const freshResult = await env2.store.deleteDevice('peer-offline');
      equal(freshResult, 'stale', 'expired authoritative sync blocks delete');
      equal(httpCounts(env2.env).del, 0, 'no DELETE when sync expired');

      const env3 = makeSignedInEnv();
      const store3 = await bootSignedIn(env3);
      await connectStore(env3, store3, { peers: basePeers() });
      env3.http.requests.length = 0;
      equal(await store3.deleteDevice('peer-offline'), 'no_credentials', 'missing credentials rejected');
      equal(env3.http.requests.length, 0, 'no HTTP without credentials');
    }
  },
  {
    name: '08 删除成功：并发点击只有一个请求，成功后更新列表与缓存',
    fn: async () => {
      let tokenGate = null;
      const { env, store } = await setupDeletable({
        httpImpl: (url, opts) => {
          if (opts.method === 'POST') {
            tokenGate = env.deferred();
            return tokenGate.promise;
          }
          if (opts.method === 'DELETE') return { responseCode: 204, result: '' };
          if (opts.method === 'GET') return offlineDeviceResponse('peer-offline');
          return { responseCode: 200, result: '{}' };
        }
      });
      const first = store.deleteDevice('peer-offline');
      await env.flush();
      equal(httpCounts(env).token, 1, 'token requested once');
      equal(store.deviceOperation('peer-offline'), 'delete', 'deleting progress before token returns');
      equal(httpCounts(env).del, 0, 'DELETE waits for token');
      const busy = await store.deleteDevice('peer-offline');
      equal(busy, 'busy', 'concurrent delete rejected per device');
      equal(httpCounts(env).token, 1, 'no second token request');
      tokenGate.resolve(tokenResponse());
      const result = await first;
      equal(result, 'ok', 'delete succeeds');
      equal(store.deviceOperation('peer-offline'), '', 'delete progress cleared');
      equal(httpCounts(env).del, 1, 'exactly one DELETE');
      const snap = store.getSnapshot();
      equal(snap.devices.some((d) => d.id === 'peer-offline'), false, 'device removed from list');
      const cacheRaw = String(env.prefs.data.get('device_cache'));
      check(cacheRaw.length > 0 && !cacheRaw.includes('peer-offline'), 'cache updated without deleted device');
      equal(await store.deleteDevice('peer-offline'), 'stale', 'second delete after success finds no target');
      equal(httpCounts(env).del, 1, 'no extra DELETE');
      check(!env.logText().includes('secret-test'), 'client secret not logged');
      check(!env.logText().includes('access-token-test'), 'access token not logged');
    }
  },
  {
    name: '08 删除确认期间目标上线/消失/换号/凭据变更：取令牌后复核失败均不发送 DELETE',
    fn: async () => {
      async function scenario(mutate) {
        let gate = null;
        const { env, store } = await setupDeletable({
          httpImpl: (url, opts) => {
            if (opts.method === 'POST') {
              gate = env.deferred();
              return gate.promise;
            }
            return { responseCode: 204, result: '' };
          }
        });
        const pending = store.deleteDevice('peer-offline');
        await env.flush();
        equal(httpCounts(env).token, 1, 'token request started');
        await mutate(env, store);
        gate.resolve(tokenResponse());
        const result = await pending;
        equal(result, 'stale', 'post-token recheck rejects delete');
        equal(httpCounts(env).del, 0, 'zero DELETE after recheck failure');
        return { env, store };
      }

      await scenario(async (env, store) => {
        const active = currentOp(store);
        const peers = basePeers();
        const onlinePeer = peers.find((p) => p.id === 'peer-offline');
        onlinePeer.status = 'online';
        env.setFileStatus(confirmStatus(env, active, {
          peers,
          updatedAtMs: env.clock.now,
          heartbeatMs: env.clock.now
        }));
        await env.advance(300);
        const target = store.getSnapshot().devices.find((d) => d.id === 'peer-offline');
        equal(target.presence, 1, 'target became online before token resolves');
      });

      await scenario(async (env, store) => {
        const active = currentOp(store);
        env.setFileStatus(confirmStatus(env, active, {
          peers: basePeers().filter((p) => p.id !== 'peer-offline'),
          updatedAtMs: env.clock.now,
          heartbeatMs: env.clock.now
        }));
        await env.advance(300);
      });

      await scenario(async (env, store) => {
        const active = currentOp(store);
        env.setFileStatus(confirmStatus(env, active, {
          peers: basePeers(),
          loginName: 'bob@example.test',
          displayName: 'Bob',
          tailnet: 'other.tailnet.ts.net',
          updatedAtMs: env.clock.now,
          heartbeatMs: env.clock.now
        }));
        await env.advance(300);
        await env.flush();
        equal(store.getSnapshot().account.loginName, 'bob@example.test', 'account switched during token fetch');
      });

      await scenario(async (env, store) => {
        equal(await store.clearApiCredentials(), true, 'credentials cleared during token fetch');
      });
    }
  },
  {
    name: '08 删除结果：401/403/404/超时查询/5xx 均不盲目重复 DELETE',
    fn: async () => {
      async function run(deleteBehavior, queryCode, tokenCode = 200) {
        const counts = { del: 0, get: 0, token: 0 };
        const { env, store } = await setupDeletable({
          httpImpl: (url, opts) => {
            if (opts.method === 'POST') {
              counts.token++;
              if (tokenCode !== 200) return { responseCode: tokenCode, result: '{}' };
              return tokenResponse();
            }
            if (opts.method === 'DELETE') {
              counts.del++;
              if (deleteBehavior === 'timeout') {
                const error = new Error('timeout');
                error.code = 0;
                throw error;
              }
              return { responseCode: deleteBehavior, result: '' };
            }
            if (opts.method === 'GET') {
              counts.get++;
              // 第一次 GET 为提交前权威复核，明确离线才允许 DELETE；之后的 GET 仅来自超时结果查询。
              if (counts.get === 1) return offlineDeviceResponse('peer-offline');
              if (queryCode === 'timeout') {
                const error = new Error('timeout');
                error.code = 0;
                throw error;
              }
              return { responseCode: queryCode, result: '{}' };
            }
            return { responseCode: 200, result: '{}' };
          }
        });
        const result = await store.deleteDevice('peer-offline');
        return { result, counts, env, store };
      }

      let outcome = await run(204, 200, 401);
      equal(outcome.result, 'unauthorized', 'token 401 error surfaced');
      equal(outcome.counts.del, 0, 'no DELETE on token 401');
      outcome = await run(204, 200, 403);
      equal(outcome.result, 'forbidden', 'token 403 error surfaced');
      equal(outcome.counts.del, 0, 'no DELETE on token 403');
      outcome = await run(401, 200);
      equal(outcome.result, 'unauthorized', 'DELETE 401 reported');
      equal(outcome.counts.del, 1, 'single DELETE for 401');
      outcome = await run(403, 200);
      equal(outcome.result, 'forbidden', 'DELETE 403 reported');
      equal(outcome.counts.del, 1, 'single DELETE for 403');
      outcome = await run(500, 200);
      equal(outcome.result, 'failed', 'DELETE 5xx reported');
      equal(outcome.counts.del, 1, 'single DELETE for 5xx');
      equal(outcome.env.http.requests.filter((r) => r.opts.method === 'DELETE').length, 1, 'no retry DELETE');

      outcome = await run(404, 200);
      equal(outcome.result, 'ok', 'DELETE 404 treated idempotent success');
      equal(outcome.counts.del, 1, 'single DELETE for 404');
      equal(outcome.store.getSnapshot().devices.some((d) => d.id === 'peer-offline'), false, 'device removed on 404');

      outcome = await run('timeout', 404);
      equal(outcome.result, 'ok', 'timeout then query not_found confirms ok');
      equal(outcome.counts.del, 1, 'single DELETE before query');
      equal(outcome.counts.get, 2, 'preflight plus one query after timeout');
      equal(outcome.store.getSnapshot().devices.some((d) => d.id === 'peer-offline'), false, 'device removed after query not_found');

      outcome = await run('timeout', 200);
      equal(outcome.result, 'still_exists', 'timeout then query exists reports still_exists');
      equal(outcome.counts.del, 1, 'no repeated DELETE on still_exists');
      equal(outcome.counts.get, 2, 'preflight plus one result query');
      equal(outcome.store.getSnapshot().devices.some((d) => d.id === 'peer-offline'), true, 'device kept when still exists');

      outcome = await run('timeout', 'timeout');
      equal(outcome.result, 'unknown_result', 'timeout and failed query reported unknown_result');
      equal(outcome.counts.del, 1, 'no repeated DELETE on unknown_result');
      equal(outcome.counts.get, 2, 'preflight plus one failed result query');
      equal(outcome.store.getSnapshot().devices.some((d) => d.id === 'peer-offline'), true, 'device kept on unknown result');
    }
  },
  {
    name: '08 删除前置：服务端已上线而本地记录陈旧，提交前权威复核必须阻止 DELETE',
    fn: async () => {
      const methods = [];
      const { env, store } = await setupDeletable({
        httpImpl: (url, opts) => {
          methods.push(opts.method);
          if (opts.method === 'POST') return tokenResponse();
          if (opts.method === 'GET') {
            return {
              responseCode: 200,
              result: JSON.stringify({ id: 'peer-offline', status: 'online', online: true, isSelf: false })
            };
          }
          return { responseCode: 204, result: '' };
        }
      });
      const result = await store.deleteDevice('peer-offline');
      equal(result, 'online', 'authoritative online state blocks delete');
      check(methods.includes('GET'), 'preflight fetched authoritative state');
      check(!methods.includes('DELETE'), 'no DELETE sent when server reports online');
      equal(env.http.requests.filter((r) => r.opts.method === 'DELETE').length, 0, 'zero DELETE requests');
      equal(store.getSnapshot().devices.some((d) => d.id === 'peer-offline'), true, 'device kept in list');
    }
  },
  {
    name: '08 设备同步：同内容新鲜快照也更新行同步时间并保持可删除',
    fn: async () => {
      const env = makeSignedInEnv();
      const peers = [peer('peer-a', 'peer-a', '100.64.0.11', 'offline')];
      const store = await bootSignedIn(env);
      await connectStore(env, store, { peers });
      await env.flush();
      const findPeer = () => store.getSnapshot().devices.find((d) => d.id === 'peer-a');
      check(findPeer() !== undefined, 'peer mapped');
      equal(store.canDeleteDevice(findPeer()), true, 'fresh authoritative offline peer deletable');
      const next = confirmStatus(env, store.activeOpId, { peers });
      env.setFileStatus(next);
      await env.advance(2000);
      equal(store.lastAuthoritativeSyncAt, next.updatedAtMs, 'global stale stamp updated');
      equal(findPeer().syncedAt, next.updatedAtMs, 'row syncedAt advanced with same content');
      equal(store.canDeleteDevice(findPeer()), true, 'delete stays enabled after same-content refresh');
    }
  },
  {
    name: '08 设备同步：对端列表失败保留旧时间且不授权删除，仅对端成功也推进设备时间',
    fn: async () => {
      const env = makeSignedInEnv();
      const peers = [peer('peer-a', 'peer-a', '100.64.0.11', 'offline')];
      const store = await bootSignedIn(env);
      await connectStore(env, store, { peers });
      await env.flush();
      const findPeer = () => store.getSnapshot().devices.find((d) => d.id === 'peer-a');
      const originalStamp = store.lastAuthoritativeSyncAt;
      check(originalStamp > 0, 'initial sync stamp recorded');
      equal(findPeer().syncedAt, originalStamp, 'row uses initial sync stamp');

      await env.advance(1000);
      const controlOnly = confirmStatus(env, store.activeOpId, { peers, peersSyncedAtMs: originalStamp });
      env.setFileStatus(controlOnly);
      await env.advance(300);
      equal(store.lastAuthoritativeSyncAt, originalStamp, 'peers failure keeps old peers sync time');
      equal(findPeer().syncedAt, originalStamp, 'row does not gain fresh control-plane time');
      equal(store.canDeleteDevice(findPeer()), false, 'old peers without fresh list cannot authorize delete');

      await env.advance(500);
      const peersFresh = confirmStatus(env, store.activeOpId, {
        peers,
        updatedAtMs: controlOnly.updatedAtMs,
        peersSyncedAtMs: env.clock.now
      });
      const peersStamp = peersFresh.peersSyncedAtMs;
      env.setFileStatus(peersFresh);
      await env.advance(300);
      equal(store.lastAuthoritativeSyncAt, peersStamp, 'peers-only refresh advances authoritative stamp');
      equal(findPeer().syncedAt, peersStamp, 'row sync time follows peers sync time');
      equal(store.canDeleteDevice(findPeer()), true, 'fresh peers sync restores delete eligibility');
    }
  }
];
