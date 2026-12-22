import { bootSignedIn, confirmStatus, connectStore, equal, makeSignedInEnv } from './harness.mjs';

function unknownSelf(env, op, extra = {}) {
  const status = confirmStatus(env, op, extra);
  status.selfNode.status = 'unknown';
  status.peers = ['online', 'unknown', 'offline'].map((state, i) => ({
    ...status.selfNode, id: 'peer-' + state, status: state, ipv4: '100.64.0.' + (10 + i)
  }));
  return status;
}

function checkConnected(store) {
  const snapshot = store.getSnapshot();
  equal(snapshot.connection, 2, 'connected');
  equal(snapshot.connectionCached, false, 'not waiting for live map');
  equal(snapshot.devices.find(d => d.isSelf)?.presence, 1, 'confirmed self online');
  equal(snapshot.devices.find(d => d.id === 'peer-unknown')?.presence, 0, 'peer remains unknown');
  equal(snapshot.devices.find(d => d.id === 'peer-offline')?.presence, 2, 'peer remains offline');
  equal(snapshot.devices.filter(d => d.online).length, 2, 'count includes self');
}

export const tests = [
  {
    name: '冷启动扩展已受理但 socket 暂未就绪时只拉起一次',
    fn: async () => {
      const env = makeSignedInEnv({ autoReconnect: true });
      let startedAt;
      env.vpn.startImpl = () => {
        startedAt ??= env.clock.now;
        return 'ok';
      };
      env.rpc.handleConnect = () => {
        if (startedAt === undefined || env.clock.now - startedAt < 180) throw new Error('not listening');
      };
      env.rpc.auto = e => {
        if (e.command.startsWith('connect ')) env.setFileStatus(unknownSelf(env, e.opId));
        return 'OK';
      };
      const store = await bootSignedIn(env);
      await env.flush();
      await env.advance(240);
      equal(env.vpn.startCalls.length, 1, 'no duplicate launch while starting');
      checkConnected(store);
    }
  },
  {
    name: '首次连接打印注册、建流、首包、补查耗时，忽略无效诊断字段',
    fn: async () => {
      for (const queryMs of [null, 302, 'not-a-time']) {
        const env = makeSignedInEnv();
        const store = await bootSignedIn(env);
        env.rpc.auto = e => {
          if (e.command.startsWith('connect ')) {
            env.setFileStatus(unknownSelf(env, e.opId, {
              connectTiming: { registrationMs: 901, streamOpenMs: 655, firstMapMs: 21, queryMs }
            }));
          }
          return 'OK';
        };
        store.setConnected(true);
        await env.advance(300);
        checkConnected(store);
        const logs = env.logText();
        const expected = 'control registrationMs=901 streamOpenMs=655 firstMapMs=21 queryMs=';
        equal(logs.includes(expected + (queryMs ?? 'skipped')), typeof queryMs !== 'string', 'timing');
        equal(logs.includes('not-a-time'), false, 'never log arbitrary metadata');
      }
    }
  },
  {
    name: '反复连接 20 次只创建一个系统观察器，逐次解绑',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      for (let i = 1; i <= 20; i++) {
        equal((await connectStore(env, store)).connection, 2, 'connect ' + i);
        equal(env.vpn.observers.length, 1, 'single native observer');
        equal(env.vpn.observers[0].offCalls, i, 'listener released');
        store.setConnected(false);
        await env.flush();
        equal(store.getSnapshot().connection, 0, 'disconnect ' + i);
      }
    }
  },
  {
    name: '旧授权拒绝及旧清理不能影响新监听，解绑后迟到结果无效',
    fn: async () => {
      const env = makeSignedInEnv();
      const { VpnController } = env.load('entry/src/main/ets/common/VpnController.ets');
      let calls = 0;
      const first = VpnController.watchAuthorization(() => { calls += 10; });
      const observer = env.vpn.observers[0];
      const late = observer.callback;
      const second = VpnController.watchAuthorization(() => { calls++; });
      const current = observer.callback;
      first();
      late(false);
      equal(calls, 0, 'late callback ignored');
      equal(observer.offCalls, undefined, 'new callback still subscribed');
      current(false);
      equal(calls, 1, 'active callback receives denial');
      second();
      second();
      current(true);
      equal(calls, 1, 'no callback after unsubscribe');
      equal(observer.offCalls, 1, 'idempotent unsubscribe');
    }
  },
  {
    name: '冷启动先收到缓存和 ACK，只有同一挂载的新确认才让状态卡和本机同时上线',
    fn: async () => {
      const env = makeSignedInEnv({ autoReconnect: true });
      let op;
      env.rpc.auto = e => {
        if (e.command.startsWith('connect ')) {
          op = e.opId;
          env.setFileStatus(unknownSelf(env, op, { cached: true }));
        }
        return 'OK';
      };
      const store = await bootSignedIn(env);
      await env.advance(300);
      equal(store.getSnapshot().connectionCached, true, 'cache waiting');
      for (const extra of [{ stale: true }, { attached: false }, { session: 'previous' }]) {
        env.setFileStatus(unknownSelf(env, op, extra));
        await env.advance(300);
        equal(store.getSnapshot().connection, 1, 'not confirmed');
        equal(store.getSnapshot().devices.some(d => d.isSelf && d.online), false, 'no early self online');
      }
      env.setFileStatus(unknownSelf(env, op));
      await env.advance(300);
      checkConnected(store);
      const update = unknownSelf(env, op);
      update.selfNode.status = 'offline';
      env.setFileStatus(update);
      await env.advance(300);
      checkConnected(store);
      store.setConnected(false);
      await env.flush();
      equal(store.getSnapshot().devices.find(d => d.isSelf)?.presence, 2, 'disconnect clears self');
    }
  },
  {
    name: 'UI 重启接管存活扩展时本机 Online 字段缺失，仍按已确认挂载显示',
    fn: async () => {
      const env = makeSignedInEnv();
      const op = 'connect.testnonce-1-abc';
      env.setFileStatus(unknownSelf(env, op));
      env.rpc.auto = e => e.command === 'inspect' ? 'OK ' + op + ' 100.64.0.5 ymesh-test' : 'OK';
      const store = await bootSignedIn(env);
      checkConnected(store);
      equal(env.commandsOf('connect ').length, 0, 'adoption does not reconnect');
    }
  }
];
