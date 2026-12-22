import {
  createEnv,
  makeSignedInEnv,
  bootSignedIn,
  connectStore,
  confirmStatus,
  check,
  equal
} from './harness.mjs';
import fs from 'node:fs';

function newOp(env, kind) {
  const mod = env.load('entry/src/main/ets/common/OpId.ets');
  return mod.newOperationId(kind);
}

function loadExtension(env) {
  return env.load('entry/src/main/ets/vpnextension/VpnExtensionAbility.ets').default;
}

async function makeExtensionEnv(hostname = 'host-a') {
  const env = createEnv();
  env.core.inProcess.phase = 'warm';
  const Ext = loadExtension(env);
  const ext = new Ext();
  await ext.onCreate({ parameters: hostname.length > 0 ? { ymesh_hostname: hostname } : {} });
  return { env, ext };
}

async function extensionConnectedEnv() {
  const { env, ext } = await makeExtensionEnv('host-a');
  const op = newOp(env, 'connect');
  ext.noteIncoming(op, 'connect');
  const res = await ext.handleCommand('connect 100.64.0.5 host-a', op);
  equal(res, 'OK', 'extension initial connect should succeed');
  return { env, ext, op };
}

export const tests = [
  {
    name: '01 取消：首次连接失败等待重试期间取消，不再发出旧 connect 且完成清理',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      let connectAttempts = 0;
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
          connectAttempts++;
          if (connectAttempts === 1) {
            entry.client.emitClose();
            return undefined;
          }
          return 'OK';
        }
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      store.setConnected(true);
      await env.flush();
      equal(store.getSnapshot().connection, 1, 'should be connecting');
      equal(env.commandsOf('connect').length, 1, 'first connect sent');
      store.cancelConnect();
      await env.flush();
      equal(store.getSnapshot().connection, 0, 'cleanup confirmed disconnected');
      equal(env.commandsOf('disconnect').length, 1, 'disconnect sent');
      await env.advance(2000);
      equal(store.getSnapshot().connection, 0, 'must remain disconnected');
      equal(env.commandsOf('connect').length, 1, 'cancelled old connect must not be resent');
      equal(env.commandsOf('connect')[0].command, 'connect 100.64.0.5 ymesh-test', 'address and hostname passed');
      equal(store.retryTimer, -1, 'no retry scheduled after cancel');
    }
  },
  {
    name: '01 取消：授权/回复等待期间取消，disconnect 可越过在途 connect 且迟到回复不改变状态',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.auto = (entry) => {
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      store.setConnected(true);
      await env.flush();
      const held = env.lastCommand('connect');
      check(held !== null, 'connect command sent');
      store.cancelConnect();
      await env.flush();
      equal(env.commandsOf('disconnect').length, 1, 'disconnect sent while connect reply pending');
      equal(store.getSnapshot().connection, 0, 'disconnected after cleanup');
      held.reply('OK');
      await env.advance(1000);
      equal(store.getSnapshot().connection, 0, 'late connect reply must not connect');
      equal(store.activeOpId, env.lastCommand('disconnect').opId, 'old op remains invalidated');
    }
  },
  {
    name: '01 连 A → 取消 → 连 B → A 迟到，最终仅 B 存活',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      let opA = '';
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
          if (opA.length === 0) {
            opA = entry.opId;
            return undefined;
          }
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
      store.setConnected(true);
      await env.flush();
      const entryA = env.lastCommand('connect');
      equal(entryA.opId, opA, 'A connect op captured');
      store.cancelConnect();
      await env.flush();
      equal(store.getSnapshot().connection, 0, 'cancelled A disconnected');
      store.setConnected(true);
      await env.flush();
      await env.advance(300);
      const entryB = env.lastCommand('connect');
      check(entryB.opId !== opA, 'B has new op id');
      equal(store.getSnapshot().connection, 2, 'B connected');
      equal(env.core.fileStatus.session, entryB.opId, 'status belongs to B');
      entryA.reply('OK');
      await env.advance(1000);
      equal(store.getSnapshot().connection, 2, 'late A reply must not tear down B');
      equal(store.activeOpId, entryB.opId, 'B remains active');
      equal(env.commandsOf('disconnect').length, 1, 'no extra cleanup sent for B');
    }
  },
  {
    name: '01 扩展：旧操作在新意图到达后返回 superseded，create 迟到成功被回收不留 TUN',
    fn: async () => {
      const { env, ext } = await makeExtensionEnv('host-a');
      const opOld = newOp(env, 'connect');
      const opNew = newOp(env, 'connect');
      const deferred = env.deferred();
      env.vpn.createImpl = () => deferred.promise;
      ext.noteIncoming(opOld, 'connect');
      const running = ext.handleCommand('connect 100.64.0.5 host-a', opOld);
      await env.flush();
      equal(env.vpn.creates.length, 1, 'create started');
      ext.noteIncoming(opNew, 'disconnect');
      deferred.resolve(42);
      const res = await running;
      equal(res, 'ERR:superseded', 'late create result superseded');
      equal(env.vpn.destroys, 1, 'late created connection destroyed');
      equal(env.core.attachCalls.length, 0, 'no TUN attached for old op');
      const opDisconnect = newOp(env, 'disc');
      ext.noteIncoming(opDisconnect, 'disconnect');
      const cleanup = await ext.handleCommand('disconnect', opDisconnect);
      equal(cleanup, 'OK', 'no leftover connection to clean');
    }
  },
  {
    name: '02 状态确认：旧 authorized/无 ACK/缓存预载均不能点亮连接，ACK+fresh 才连接',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.setFileStatus(confirmStatus(env, 'old-session-op'));
      env.rpc.auto = (entry) => {
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      store.setConnected(true);
      await env.flush();
      const entry = env.lastCommand('connect');
      await env.advance(600);
      equal(store.getSnapshot().connection, 1, 'old authorized file (wrong session) must not confirm');
      equal(store.getSnapshot().connectionCached, false, 'old session not cached');
      entry.reply('OK');
      await env.advance(600);
      equal(store.getSnapshot().connection, 1, 'ACK + mismatched session still confirming');
      env.setFileStatus(confirmStatus(env, entry.opId, { cached: true }));
      await env.advance(300);
      equal(store.getSnapshot().connection, 1, 'cached preload must not connect');
      equal(store.getSnapshot().connectionCached, true, 'cached preload flag shown only as confirming');
      env.setFileStatus(confirmStatus(env, entry.opId));
      await env.advance(300);
      equal(store.getSnapshot().connection, 2, 'ACK + fresh authorized confirms connected');
    }
  },
  {
    name: '02 状态确认：ACK 未到但状态文件匹配也保持连接中',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.auto = (entry) => {
        if (entry.command === 'disconnect') return 'OK';
        if (entry.command === 'release') return 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        return undefined;
      };
      store.setConnected(true);
      await env.flush();
      const entry = env.lastCommand('connect');
      env.setFileStatus(confirmStatus(env, entry.opId));
      await env.advance(1000);
      equal(store.getSnapshot().connection, 1, 'no ACK yet must stay connecting');
      entry.reply('OK');
      await env.flush();
      equal(store.getSnapshot().connection, 2, 'ACK unlocks confirmation');
    }
  },
  {
    name: '02 断开：清理未确认保持 Disconnecting/错误，重试确认后才断开',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      equal(store.getSnapshot().connection, 2, 'connected first');
      let failDisconnect = true;
      env.rpc.auto = (entry) => {
        if (entry.command === 'disconnect') return failDisconnect ? 'ERR:detach' : 'OK';
        if (entry.command === 'ping') return 'OK';
        if (entry.command === 'refresh') return 'OK';
        if (entry.command === 'release') return 'OK';
        return undefined;
      };
      store.setConnected(false);
      await env.flush();
      equal(store.getSnapshot().connection, 3, 'disconnecting until confirmed');
      equal(store.getSnapshot().connectionError, 'disconnect_failed', 'failure retained');
      failDisconnect = false;
      store.setConnected(false);
      await env.flush();
      equal(store.getSnapshot().connection, 0, 'retry confirms disconnect');
      equal(store.getSnapshot().connectionError, '', 'error cleared after confirmed disconnect');
    }
  },
  {
    name: '02 已连接：控制面 stale 且心跳新鲜保持连接并标记陈旧；心跳丢失经核实后断开',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      const entry = env.lastCommand('connect');
      const base = confirmStatus(env, entry.opId);
      env.setFileStatus(Object.assign({}, base, { stale: true, updatedAtMs: env.clock.now, heartbeatMs: env.clock.now }));
      await env.advance(300);
      equal(store.getSnapshot().connection, 2, 'stale control plane keeps data channel');
      equal(store.getSnapshot().connectionStale, true, 'stale flag reflected');
      env.setFileStatus(Object.assign({}, base, {
        stale: true,
        updatedAtMs: env.clock.now - 9000,
        heartbeatMs: env.clock.now - 9000
      }));
      await env.advance(6000);
      equal(store.getSnapshot().connection, 0, 'lost heartbeat/verify failure disconnects');
      equal(store.getSnapshot().connectionError, 'core_lost', 'core_lost error surfaced');
      check(env.commandsOf('ping').length >= 1, 'verify used ping');
      check(env.commandsOf('refresh').length >= 1, 'verify used refresh');
      equal(env.commandsOf('disconnect').length, 1, 'lost connection cleaned up');
    }
  },
  {
    name: '02 已连接：状态 IPv4 变化触发安全清理并按新地址重建',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      await connectStore(env, store);
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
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
      const oldOp = env.lastCommand('connect').opId;
      env.setFileStatus(confirmStatus(env, oldOp, { ipv4: '100.64.0.6', updatedAtMs: env.clock.now, heartbeatMs: env.clock.now }));
      await env.advance(300);
      await env.flush();
      await env.advance(300);
      const connects = env.commandsOf('connect');
      check(connects.length >= 2, 'rebuild issued new connect');
      equal(connects[connects.length - 1].command, 'connect 100.64.0.6 ymesh-test', 'connect uses new address');
      equal(store.getSnapshot().connection, 2, 'reconnected after rebuild');
      equal(env.prefs.data.get('tun_address'), '100.64.0.6', 'new address persisted');
      check(connects[connects.length - 1].opId !== oldOp, 'new operation id for rebuild');
    }
  },
  {
    name: '04 地址校验与受控参数：严格解析与 VpnController 启动参数',
    fn: async () => {
      const env = createEnv();
      const params = env.load('entry/src/main/ets/common/VpnParams.ets');
      equal(params.isValidTunAddress('100.64.0.5'), true, 'valid tailnet address');
      equal(params.isValidTunAddress('100.127.255.254'), true, 'upper range valid');
      equal(params.isValidTunAddress('100.63.255.254'), false, 'below /10 rejected');
      equal(params.isValidTunAddress('100.128.0.1'), false, 'above /10 rejected');
      equal(params.isValidTunAddress('100.64.0.0'), false, 'network address rejected');
      equal(params.isValidTunAddress('100.127.255.255'), false, 'broadcast address rejected');
      equal(params.isValidTunAddress('100.64.0.255'), true, 'interior /24 last octet valid');
      equal(params.isValidTunAddress('100.64.1.0'), true, 'interior /24 first octet valid');
      equal(params.isValidTunAddress('100.64.255.255'), true, 'interior /16 last address valid');
      equal(params.isValidTunAddress('100.127.0.0'), true, 'interior /16 first address valid');
      equal(params.isValidTunAddress('100.63.255.255'), false, 'below range boundary rejected');
      equal(params.isValidTunAddress('100.128.0.0'), false, 'above range boundary rejected');
      equal(params.isValidTunAddress('100.64.256.1'), false, 'octet overflow rejected');
      equal(params.isValidTunAddress('100.64.0.1000'), false, 'four digit octet rejected');
      equal(params.isValidTunAddress('100.64.0.01'), false, 'leading zero rejected');
      equal(params.isValidTunAddress('100.064.0.1'), false, 'leading zero in second octet rejected');
      equal(params.isValidTunAddress('100.64.0.1'), true, 'gateway-less host valid');
      equal(params.isValidHostname('ymesh-test'), true, 'valid hostname');
      equal(params.isValidHostname('Bad Host'), false, 'invalid hostname rejected');
      equal(params.isValidHostname('-abc'), false, 'leading dash rejected');
      const controller = env.load('entry/src/main/ets/common/VpnController.ets').VpnController;
      const started = await controller.start(env.context, 'my-host');
      equal(started.ok, true, 'start requested');
      equal(env.vpn.startCalls[0].parameters.ymesh_hostname, 'my-host', 'hostname passed via want parameter');
      env.vpn.startImpl = () => 'denied';
      equal((await controller.start(env.context, 'my-host')).code, 'denied', 'denied distinguished');
      env.vpn.startImpl = () => 'occupied';
      equal((await controller.start(env.context, 'my-host')).code, 'occupied', 'occupied distinguished');
      env.vpn.stopImpl = () => 'missing';
      equal(await controller.stop(env.context), true, 'missing ability treated stopped');
      env.vpn.stopImpl = () => 'fail';
      equal(await controller.stop(env.context), false, 'other stop failure propagates');
    }
  },
  {
    name: '04 扩展：只使用受控参数地址与主机名，畸形参数拒绝且无硬编码回退',
    fn: async () => {
      const { env, ext } = await makeExtensionEnv('host-a');
      equal(env.core.warmStarts.length, 1, 'onCreate warm started with controlled hostname');
      equal(env.core.warmStarts[0].hostname, 'host-a', 'hostname from want');
      equal(env.core.warmStarts[0].dataDir, '/data/ymesh-test', 'data dir from context');
      env.core.warmStarts.length = 0;
      const Ext = loadExtension(env);
      const bad = new Ext();
      await bad.onCreate({ parameters: { ymesh_hostname: 'Bad Host!' } });
      equal(env.core.warmStarts.length, 0, 'malformed hostname not started');
      const op = newOp(env, 'connect');
      ext.noteIncoming(op, 'connect');
      const badAddr = await ext.handleCommand('connect 100.128.0.5 host-a', op);
      equal(badAddr, 'ERR:args', 'out-of-range address rejected');
      const badHost = await ext.handleCommand('connect 100.64.0.5 BAD', op);
      equal(badHost, 'ERR:args', 'malformed hostname rejected');
      equal(env.vpn.creates.length, 0, 'no VPN created for malformed args');
      const op2 = newOp(env, 'connect');
      ext.noteIncoming(op2, 'connect');
      const ok = await ext.handleCommand('connect 100.64.0.5 host-a', op2);
      equal(ok, 'OK', 'valid connect succeeds');
      equal(env.vpn.creates.length, 1, 'create called once');
      const config = env.vpn.creates[0];
      equal(config.addresses[0].address.address, '100.64.0.5', 'create receives controlled address');
      equal(config.addresses[0].prefixLength, 32, 'single host address');
      equal(config.routes[0].destination.address.address, '100.64.0.0', 'route limited to tailnet');
      equal(config.routes[0].destination.prefixLength, 10, 'route /10');
      equal(config.routes[0].isDefaultRoute, false, 'never default route');
      equal(config.routes[0].hasGateway, false, 'no gateway');
      equal(config.mtu, 1280, 'mtu unchanged');
      equal(config.isIPv4Accepted, true, 'ipv4 accepted');
      equal(config.isIPv6Accepted, false, 'ipv6 not taken over');
      equal(env.core.attachCalls.length, 1, 'attach called once');
      equal(env.core.attachCalls[0].fd, 42, 'attach gets created fd');
      equal(env.core.attachCalls[0].session, op2, 'attach bound to operation id');
      const extSource = fs.readFileSync('entry/src/main/ets/vpnextension/VpnExtensionAbility.ets', 'utf8');
      check(!extSource.includes('100.64.0.1'), 'no hardcoded fallback address in extension');
      check(!extSource.includes('getPreferences'), 'extension does not read shared preferences');
    }
  },
  {
    name: '04 首次无地址：由内核会话刷新取得地址后交接扩展，不使用硬编码或旧缓存',
    fn: async () => {
      const env = makeSignedInEnv({ tunAddress: '' });
      const store = await bootSignedIn(env);
      env.setCoreStatus(confirmStatus(env, '', { ipv4: '100.64.0.7' }));
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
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
      store.setConnected(true);
      await env.flush();
      await env.advance(300);
      await env.flush();
      const connects = env.commandsOf('connect');
      equal(connects.length, 1, 'extension connect sent after session refresh');
      equal(connects[0].command, 'connect 100.64.0.7 ymesh-test', 'uses address from kernel status');
      equal(env.core.loginStarts.length, 1, 'UI core session refresh started');
      equal(env.core.loginStarts[0].authKey, '', 'no auth key used for session refresh');
      check(env.core.stopAndWaitCalls >= 1, 'handoff confirmed UI core stopped');
      equal(store.getSnapshot().connection, 2, 'connected after handoff');
      equal(env.prefs.data.get('tun_address'), '100.64.0.7', 'address persisted for next fast start');
    }
  },
  {
    name: '02 扩展：detach 失败、destroy 失败、停稳超时均不报告成功',
    fn: async () => {
      const first = await extensionConnectedEnv();
      first.env.vpn.destroyImpl = () => {
        throw new Error('destroy failed');
      };
      const opDestroy = newOp(first.env, 'disc');
      first.ext.noteIncoming(opDestroy, 'disconnect');
      equal(await first.ext.handleCommand('disconnect', opDestroy), 'ERR:destroy', 'destroy failure reported');
      equal(first.ext.vpnActive, true, 'still active after destroy failure');
      first.env.vpn.destroyImpl = null;
      const opRetry = newOp(first.env, 'disc');
      first.ext.noteIncoming(opRetry, 'disconnect');
      equal(await first.ext.handleCommand('disconnect', opRetry), 'OK', 'destroy retry succeeds');
      equal(first.ext.vpnActive, false, 'inactive after confirmed cleanup');
      const opRelease = newOp(first.env, 'release');
      first.ext.noteIncoming(opRelease, 'release');
      first.env.core.stopAndWaitResult = 0;
      equal(await first.ext.handleCommand('release', opRelease), 'ERR:stop', 'stop timeout not reported as success');
      const opRelease2 = newOp(first.env, 'release');
      first.ext.noteIncoming(opRelease2, 'release');
      first.env.core.stopAndWaitResult = 1;
      equal(await first.ext.handleCommand('release', opRelease2), 'OK', 'release succeeds after stop confirmed');

      const second = await extensionConnectedEnv();
      const opDetach = newOp(second.env, 'disc');
      second.env.core.detachResult = 0;
      second.ext.noteIncoming(opDetach, 'disconnect');
      equal(await second.ext.handleCommand('disconnect', opDetach), 'ERR:detach', 'detach failure reported');
      equal(second.ext.vpnActive, true, 'still active after detach failure');
      second.env.core.detachResult = 1;
      const opDetachRetry = newOp(second.env, 'disc');
      second.ext.noteIncoming(opDetachRetry, 'disconnect');
      equal(await second.ext.handleCommand('disconnect', opDetachRetry), 'OK', 'detach retry succeeds');
      equal(second.ext.vpnActive, false, 'inactive after detach retry confirmed');
    }
  },
  {
    name: '02 状态确认：同会话仅有缓存预载时，确认总期限到达后退出连接中',
    fn: async () => {
      const env = makeSignedInEnv();
      const store = await bootSignedIn(env);
      env.rpc.auto = (entry) => {
        if (entry.command.startsWith('connect ')) {
          env.setFileStatus(confirmStatus(env, entry.opId, { cached: true, updatedAtMs: 0 }));
        }
        return 'OK';
      };
      store.setConnected(true);
      await env.flush();
      const deadline = store.confirmDeadline;
      check(deadline > 0, 'confirm deadline recorded');
      await env.advance(35000);
      check(store.getSnapshot().connection !== 1, 'overdue cached confirmation must leave connecting');
      equal(store.getSnapshot().connection, 0, 'overdue connect cleaned up');
    }
  },
  {
    name: '01 取消：缺地址刷新 UI 内核期间取消，必须停稳内核',
    fn: async () => {
      const env = makeSignedInEnv({ tunAddress: '' });
      env.rpc.auto = () => 'OK';
      const store = await bootSignedIn(env);
      store.setConnected(true);
      await env.flush();
      equal(env.core.loginStarts.length, 1, 'UI core session refresh started');
      const stopsBefore = env.core.stopCalls + env.core.stopAndWaitCalls;
      store.cancelConnect();
      await env.flush();
      const stops = env.core.stopCalls + env.core.stopAndWaitCalls - stopsBefore;
      check(stops > 0, 'cancel must stop UI-owned core');
      equal(store.getSnapshot().connection, 0, 'connection confirmed disconnected');
    }
  },
  {
    name: '01 扩展：同毫秒旧 connect 不能覆盖新 disconnect',
    fn: async () => {
      const { env, ext } = await makeExtensionEnv('host-a');
      const oldOp = newOp(env, 'connect');
      const newerOp = newOp(env, 'disc');
      ext.noteIncoming(newerOp, 'disconnect');
      ext.noteIncoming(oldOp, 'connect');
      const reply = await ext.handleCommand('connect 100.64.0.5 host-a', oldOp);
      check(reply !== 'OK', 'stale connect must not reply OK');
    }
  },
  {
    name: '02 扩展：销毁开始后迟到的 create 成功只回收，不得挂载 TUN',
    fn: async () => {
      const { env, ext } = await makeExtensionEnv('host-a');
      const id = newOp(env, 'connect');
      const gate = env.deferred();
      env.vpn.createImpl = () => gate.promise;
      ext.noteIncoming(id, 'connect');
      const running = ext.handleCommand('connect 100.64.0.5 host-a', id);
      await env.flush();
      equal(env.vpn.creates.length, 1, 'create started');
      const destroy = ext.onDestroy();
      await env.flush();
      gate.resolve(42);
      const reply = await running;
      await destroy;
      equal(env.core.attachCalls.length, 0, 'late create after destroy must not attach');
      check(reply !== 'OK', 'destroyed extension must not report OK');
    }
  },
  {
    name: '04 地址归属：无身份归属的旧地址不得直接用于 connect',
    fn: async () => {
      const env = makeSignedInEnv({ tunAddress: '100.64.0.88' });
      env.rpc.auto = () => 'OK';
      const store = await bootSignedIn(env);
      store.setConnected(true);
      await env.flush();
      await env.advance(300);
      await env.flush();
      equal(env.commandsOf('connect 100.64.0.88 ').length, 0, 'unowned address must not be used');
      check(env.core.loginStarts.length >= 1, 'session refresh launched to obtain owned address');
    }
  },
  {
    name: '02 恢复：RPC 不通且无法确认释放时不得进入身份恢复',
    fn: async () => {
      const env = makeSignedInEnv();
      env.rpc.auto = () => 'OK';
      const store = await bootSignedIn(env);
      env.rpc.connectFails = true;
      const res = await store.restoreIdentity('alice@example.test|tailnet.test.ts.net');
      check(res !== 'ok', 'restore must not report success without confirmed release');
      equal(env.core.restoreCalls, 0, 'NAPI restore not invoked without release evidence');
    }
  },
  {
    name: '05 拒绝：RPC 建连过程中已收到拒绝，放行后不得再发送 connect',
    fn: async () => {
      const env = makeSignedInEnv();
      env.rpc.auto = () => 'OK';
      const store = await bootSignedIn(env);
      const gate = env.deferred();
      env.rpc.handleConnect = () => gate.promise;
      store.setConnected(true);
      await env.flush();
      check(env.rpc.connectCalls.length > 0, 'rpc connect started');
      env.vpn.observers.at(-1).callback(false);
      gate.resolve();
      await env.flush();
      equal(env.commandsOf('connect ').length, 0, 'denial during rpc connect blocks connect command');
      check(store.getSnapshot().connection !== 2, 'must not connect after denial');
    }
  },
  {
    name: '02 UI 重启：扩展仍存活时接管挂载会话，不得发送 connect/disconnect 或销毁连接',
    fn: async () => {
      const { env, ext } = await makeExtensionEnv('host-a');
      const mount = newOp(env, 'connect');
      ext.noteIncoming(mount, 'connect');
      equal(await ext.handleCommand('connect 100.64.0.5 host-a', mount), 'OK', 'extension mounted session');
      const ui = makeSignedInEnv({ autoReconnect: true, hostname: 'host-a' });
      ui.setFileStatus(confirmStatus(ui, mount, { hostname: 'host-a' }));
      ui.rpc.auto = (entry) => {
        ext.noteIncoming(entry.opId, entry.command.split(' ')[0]);
        return ext.handleCommand(entry.command, entry.opId);
      };
      const store = await bootSignedIn(ui);
      await ui.flush();
      equal(env.vpn.destroys, 0, 'surviving extension connection must not be destroyed');
      equal(ui.commandsOf('connect ').length, 0, 'no connect sent on adoption');
      equal(ui.commandsOf('disconnect').length, 0, 'no disconnect sent on adoption');
      equal(store.getSnapshot().connection, 2, 'adopted session shown as connected');
    }
  }
];
