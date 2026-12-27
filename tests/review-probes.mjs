// 在项目根目录执行 node tests/review-probes.mjs。只调用项目的测试替身，不访问真实设备、网络和文件身份。
import {createEnv, makeSignedInEnv, bootSignedIn, connectStore, confirmStatus} from '../tests/regression/harness.mjs'
import assert from 'node:assert/strict'
let failed = 0, count = 0
async function check(name, run) {
  name = 'T' + String(++count).padStart(2,'0') + ' 计划 ' + name
  try { await run(); console.log('PASS', name) }
  catch (e) { failed++; console.log('FAIL', name, e.message) }
}
async function setup(options) {
  const env = makeSignedInEnv(options)
  env.rpc.auto = () => 'OK'
  const store = await bootSignedIn(env)
  await env.flush()
  return {env, store}
}
async function extension() {
  const env = createEnv()
  env.core.inProcess.phase = 'warm'
  const Ext = env.load('entry/src/main/ets/vpnextension/VpnExtensionAbility.ets').default
  const ext = new Ext()
  await ext.onCreate({parameters: {ymesh_hostname:'host-a'}})
  return {env, ext, op:env.load('entry/src/main/ets/common/OpId.ets').newOperationId}
}
await check('03 成功退出后重新启动，清理标记应为假', async () => {
  const {store, env} = await setup()
  assert.equal(await store.signOut(), true)
  const reboot = createEnv()
  for (const [k,v] of env.prefs.data) reboot.setPref(k,v)
  const next = await bootSignedIn(reboot)
  assert.equal(next.getSnapshot().cleanupPending, false, 'persisted=' + JSON.stringify(env.prefs.data.get('cleanup_pending')) + ' pending=' + next.getSnapshot().cleanupPending)
})
await check('03 偏好全部拒写时退出不能报告成功', async () => {
  const {store, env} = await setup()
  env.prefs.failAllPuts = true
  const result = await store.signOut()
  assert.ok(!result || env.prefs.data.get('signed_in') === false, 'success=' + result + ' signed_in=' + env.prefs.data.get('signed_in'))
})
await check('03 恢复未完成时禁止启动连接', async () => {
  const {store,env} = await setup()
  const gate = env.deferred()
  env.core.restoreHook = () => gate.promise
  const restore = store.restoreIdentity('alice@example.test|tailnet.test.ts.net')
  await env.flush()
  assert.equal(env.core.restoreCalls,1)
  store.setConnected(true)
  await env.flush()
  const n = env.commandsOf('connect ').length
  gate.resolve(1)
  await restore
  assert.equal(n,0,'connect during restore=' + n)
})
await check('02 仅有同会话缓存，确认超时应退出连接中', async () => {
  const {env,store} = await setup()
  env.rpc.auto = entry => {
    if (entry.command.startsWith('connect ')) env.setFileStatus(confirmStatus(env,entry.opId,{cached:true,updatedAtMs:0}))
    return 'OK'
  }
  store.setConnected(true)
  await env.flush()
  const deadline = store.confirmDeadline
  assert.ok(deadline>0)
  await env.advance(35000)
  assert.notEqual(store.getSnapshot().connection,1,'connection=' + store.getSnapshot().connection + ' overdue(ms)=' + (env.clock.now-deadline))
})
await check('01 缺地址时取消连接应停止 UI 内核',async () => {
  const {env,store} = await setup({tunAddress:''})
  store.setConnected(true)
  await env.flush()
  assert.equal(env.core.loginStarts.length,1)
  const before = env.core.stopCalls + env.core.stopAndWaitCalls
  store.cancelConnect()
  await env.flush()
  const stops = env.core.stopCalls + env.core.stopAndWaitCalls - before
  assert.ok(stops>0,'stops=' + stops + ' connection=' + store.getSnapshot().connection)
})
await check('01 同毫秒的旧 connect 不能覆盖新 disconnect', async () => {
  const {ext,op} = await extension()
  const old = op('connect'), newer = op('disc')
  ext.noteIncoming(newer,'disconnect')
  ext.noteIncoming(old,'connect')
  const reply = await ext.handleCommand('connect 100.64.0.5 host-a',old)
  assert.notEqual(reply,'OK','old connect replied ' + reply)
})
await check('02 销毁开始后 create 迟到成功不得再 attach', async () => {
  const {env,ext,op} = await extension()
  const id = op('connect'), gate = env.deferred()
  env.vpn.createImpl = () => gate.promise
  ext.noteIncoming(id,'connect')
  const running = ext.handleCommand('connect 100.64.0.5 host-a',id)
  await env.flush()
  assert.equal(env.vpn.creates.length,1)
  const destroy = ext.onDestroy()
  await env.flush()
  gate.resolve(42)
  const reply = await running
  await destroy
  assert.equal(env.core.attachCalls.length,0,'attach=' + env.core.attachCalls.length + ' reply=' + reply)
})
await check('04 无身份归属的旧地址不得直接用于 connect', async () => {
  const {env,store} = await setup({tunAddress:'100.64.0.88'})
  store.setConnected(true)
  await env.flush()
  assert.equal(env.commandsOf('connect 100.64.0.88 ').length,0,'commands with old address=' + env.commandsOf('connect 100.64.0.88 ').length)
})
await check('08 服务端已上线且本地未推送，不能发 DELETE', async () => {
  const {env,store} = await setup()
  const peer = {id:'peer-offline',hostname:'a',dnsName:'a.example.test',ipv4:'100.64.0.11',ipv6:'',status:'offline',lastSeen:'',keyExpiry:'',tailnet:'tailnet.test.ts.net',latencyMs:-1}
  await connectStore(env,store,{peers:[peer]})
  assert.equal(await store.setApiCredentials('cid-test','secret-test'),'ok')
  const methods = []
  env.http.impl = (_url,opts) => {
    methods.push(opts.method)
    if (opts.method==='POST') return {responseCode:200,result:JSON.stringify({access_token:'test'})}
    if (opts.method==='GET') return {responseCode:200,result:JSON.stringify({id:peer.id,online:true,status:'online'})}
    return {responseCode:204,result:''}
  }
  const result = await store.deleteDevice(peer.id)
  assert.ok(!methods.includes('DELETE'),'requests=' + methods.join(',') + ' result=' + result)
})
await check('02 RPC 不通且只有系统受理时不应进入身份恢复', async () => {
  const {env,store} = await setup()
  env.rpc.connectFails = true
  await store.restoreIdentity('alice@example.test|tailnet.test.ts.net')
  assert.equal(env.core.restoreCalls,0,'release=' + env.commandsOf('release').length + ' stopRequests=' + env.vpn.stopCalls.length + ' restore=' + env.core.restoreCalls)
})
await check('05 RPC 正在建连时已收到拒绝，不得再发 connect', async () => {
  const {env,store} = await setup()
  const gate = env.deferred()
  env.rpc.handleConnect = () => gate.promise
  store.setConnected(true)
  await env.flush()
  assert.ok(env.rpc.connectCalls.length>0)
  env.vpn.observers.at(-1).callback(false)
  gate.resolve()
  await env.flush()
  assert.equal(env.commandsOf('connect ').length,0,'connect after denial=' + env.commandsOf('connect ').length)
})
await check('07 只有主机名和网络名不能证明账号归属', async () => {
  const {env,store} = await setup()
  env.rpc.auto = entry => {
    if (entry.command.startsWith('connect ')) env.setFileStatus(confirmStatus(env,entry.opId,{loginName:'',hostname:'ymesh-test'}))
    return 'OK'
  }
  store.setConnected(true)
  await env.flush()
  await env.advance(300)
  const result = await store.setApiCredentials('cid-test','secret-test')
  assert.notEqual(result,'ok','accountIsHostname=' + (store.getSnapshot().account?.loginName==='ymesh-test') + ' save=' + result)
})
await check('07 更换凭据时读取失败不得破坏旧资产', async () => {
  const {env,store} = await setup()
  await connectStore(env,store)
  assert.equal(await store.setApiCredentials('cid-a','synthetic-a'),'ok')
  const before = structuredClone(env.asset.store)
  env.asset.failLoadCode = 999
  const result = await store.setApiCredentials('cid-b','synthetic-b')
  const unchanged = before.size===env.asset.store.size && [...before].every(([k,v])=>env.asset.store.has(k) && Buffer.from(v).equals(Buffer.from(env.asset.store.get(k))))
  assert.ok(unchanged,'result=' + result + ' assetUnchanged=' + unchanged)
})
await check('07 保存凭据途中登出，迟到写入不能再激活配置', async () => {
  const {env,store} = await setup()
  await connectStore(env,store)
  const gate = env.deferred()
  env.asset.addHook = () => gate.promise
  const pending = store.setApiCredentials('cid-test','synthetic')
  await env.flush()
  assert.ok(env.asset.addCalls.length>0)
  const logout = store.signOut()
  await env.flush()
  gate.resolve()
  const [saved, signedOut] = await Promise.all([pending,logout])
  assert.ok(signedOut && !store.getSnapshot().apiConfigured,'saved=' + saved + ' signedOut=' + signedOut + ' configured=' + store.getSnapshot().apiConfigured)
})
await check('08 同内容的新鲜快照应同步设备时间', async () => {
  const {env,store} = await setup()
  const peers = [{id:'peer-a',hostname:'a',dnsName:'a.example.test',ipv4:'100.64.0.11',ipv6:'',status:'offline',lastSeen:'',keyExpiry:'',tailnet:'tailnet.test.ts.net',latencyMs:-1}]
  await connectStore(env,store,{peers})
  const findPeer = () => store.getSnapshot().devices.find(d=>d.id==='peer-a')
  assert.ok(store.canDeleteDevice(findPeer()))
  const next = confirmStatus(env,store.activeOpId,{peers})
  env.setFileStatus(next)
  await env.advance(2000)
  assert.equal(store.lastAuthoritativeSyncAt,next.updatedAtMs)
  assert.equal(findPeer().syncedAt,next.updatedAtMs,'lag(ms)=' + (next.updatedAtMs-findPeer().syncedAt) + ' canDelete=' + store.canDeleteDevice(findPeer()))
})
await check('02 UI 重启，扩展仍在线时不得直接断开幸存会话', async () => {
  const {env,ext,op} = await extension()
  const mount = op('connect')
  ext.noteIncoming(mount,'connect')
  assert.equal(await ext.handleCommand('connect 100.64.0.5 host-a',mount),'OK')
  const ui = makeSignedInEnv({autoReconnect:true,hostname:'host-a'})
  ui.setFileStatus(confirmStatus(ui,mount,{hostname:'host-a'}))
  ui.rpc.auto = entry => {
    ext.noteIncoming(entry.opId,entry.command.split(' ')[0])
    return ext.handleCommand(entry.command,entry.opId)
  }
  await bootSignedIn(ui)
  await ui.flush()
  assert.equal(env.vpn.destroys,0,'commands=' + ui.rpc.commands.map(x=>x.command.split(' ')[0]).join(',') + ' destroy=' + env.vpn.destroys)
})
console.log('total=' + count + ' failed=' + failed)
process.exitCode = failed ? 1 : 0
