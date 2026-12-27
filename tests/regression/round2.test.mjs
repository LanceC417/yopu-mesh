// 使用真实 Store、扩展和桥接封装，系统能力与网络由本地替身提供。
import {createEnv,makeSignedInEnv,bootSignedIn,connectStore,confirmStatus} from './harness.mjs'
import assert from 'node:assert/strict'
export const tests = []
function check(name,fn) { tests.push({name,fn}) }
const peer = {id:'nTestNode',hostname:'host',dnsName:'host.example.test',ipv4:'100.64.0.6',ipv6:'',
  status:'offline',lastSeen:'',keyExpiry:'',tailnet:'tailnet.test.ts.net',latencyMs:-1}
async function setup() {
  const env = makeSignedInEnv()
  const store = await bootSignedIn(env)
  await connectStore(env,store,{peers:[peer]})
  assert.equal(store.getSnapshot().connection,2)
  assert.equal(await store.setApiCredentials('old-client','old-test-value'),'ok')
  return {env,store}
}
function httpStub(env, body) {
  const calls = []
  env.http.impl = async (_,options) => {
    calls.push(options.method)
    if (options.method==='POST') return {responseCode:200,result:JSON.stringify({access_token:'test'})}
    if (options.method==='GET') return {responseCode:200,result:JSON.stringify(await body())}
    return {responseCode:204,result:''}
  }
  return calls
}
check('N01 目标 nodeId 相同，旧版 id 不应造成目标不匹配',async()=>{
  const {env,store} = await setup()
  // 仅抽取公开 Device 中涉及判定的字段，不推定未连控制面就可删除。
  const calls = httpStub(env,()=>({id:'123456789',nodeId:peer.id,connectedToControl:false,lastSeen:'2025-12-01T00:00:00Z'}))
  const pending = store.deleteDevice(peer.id)
  await env.advance(5500)
  const result = await pending
  assert.equal(env.commandsOf('refresh').length,1)
  assert.ok(calls.includes('GET'))
  assert.ok(result!=='stale' && !calls.includes('DELETE'),'result='+result+' calls='+calls)
})
for (const [name,body] of [
  ['N02 缺目标 ID 时禁止删除',{...validResponse(),nodeId:undefined,id:undefined}],
  ['N03 状态冲突时禁止删除',{...validResponse(),status:'offline',online:true,connectedToControl:true}]
]) check(name,async()=>{
  const {env,store} = await setup()
  const calls = httpStub(env,()=>body)
  assert.equal(store.getSnapshot().apiConfigured,true)
  const result = await store.deleteDevice(peer.id)
  assert.equal(env.commandsOf('refresh').length,0)
  assert.ok(calls.includes('GET'))
  assert.ok(!calls.includes('DELETE'),'result='+result+' calls='+calls)
})
check('N04 退出已开始，迟到的预检不能再提交删除',async()=>{
  const {env,store} = await setup()
  const query=env.deferred(), logout=env.deferred()
  env.core.logoutHook=()=>logout.promise
  const calls=httpStub(env,()=>query.promise)
  const pending=store.deleteDevice(peer.id)
  await env.flush()
  assert.ok(calls.includes('GET'))
  const out=store.signOut()
  await env.flush()
  assert.equal(env.core.logoutCalls,1)
  query.resolve(validResponse())
  const result=await pending
  logout.resolve(1)
  await out
  assert.equal(result,'stale')
  assert.ok(!calls.includes('DELETE'),'result='+result+' calls='+calls)
})
check('N05 清理失败后冷启动，扩展确已不存在时能恢复清理',async()=>{
  const env=createEnv()
  env.setPref('cleanup_pending',true)
  env.rpc.connectFails=true
  env.vpn.stopImpl=()=>{ throw Object.assign(new Error('absent'),{code:16000001}) }
  const store=await bootSignedIn(env)
  assert.equal(store.getSnapshot().cleanupPending,true)
  const results=[]
  for(let i=0;i<3;i++) results.push(await store.retryPendingCleanup())
  assert.ok(!store.getSnapshot().cleanupPending,'results='+results+' logoutCalls='+env.core.logoutCalls+' systemStops='+env.vpn.stopCalls.length)
})
check('N06 旧账户的扩展不能由另一个账号自动接管',async()=>{
  const env=makeSignedInEnv({loginName:'bob@example.test',addressNode:'bob-node'})
  const mount='connect.testnonce-1-abc'
  env.setFileStatus(confirmStatus(env,mount,{loginName:'alice@example.test'}))
  env.rpc.auto=e=>e.command==='inspect'?'OK '+mount+' 100.64.0.5 ymesh-test':'OK'
  const store=await bootSignedIn(env)
  const s=store.getSnapshot()
  assert.ok(s.connection!==2 && s.account?.loginName!=='alice@example.test',
    'connected='+(s.connection===2)+' accountReplaced='+(s.account?.loginName==='alice@example.test'))
})
check('N07 取消后迟到的 inspect 不得恢复已取消的连接',async()=>{
  const env=makeSignedInEnv()
  const store=await bootSignedIn(env)
  const gate=env.deferred()
  const mount='connect.testnonce-1-abc'
  env.rpc.auto=e=>e.command.startsWith('connect ')?'ERR:active':e.command==='inspect'?gate.promise:'OK'
  store.setConnected(true)
  await env.flush()
  assert.equal(env.commandsOf('inspect').length,2)
  store.cancelConnect()
  await env.flush()
  const cancelled=store.getSnapshot().connection
  env.setFileStatus(confirmStatus(env,mount))
  gate.resolve('OK '+mount+' 100.64.0.5 ymesh-test')
  await env.flush()
  const after=store.getSnapshot().connection
  assert.notEqual(after,2,'after cancel='+cancelled+' after late inspect='+after)
})
check('N08 对端同步时间为零，不能借用本机时间授权删除',async()=>{
  const {env,store}=await setup()
  env.setFileStatus(confirmStatus(env,store.activeOpId,{peers:[peer],peersSyncedAtMs:0}))
  await env.advance(1500)
  const device=store.getSnapshot().devices.find(d=>d.id===peer.id)
  assert.ok(device)
  assert.ok(!store.canDeleteDevice(device),'canDelete=true')
})
check('N09 偏好写失败并且资产回滚也失败，重启后不自动启用混合凭据',async()=>{
  const {env,store}=await setup()
  env.prefs.failPutKeys.add('api_client_id')
  env.asset.addHook=(_,value)=>{if(value==='old-test-value') throw new Error('rollback failed')}
  assert.equal(await store.setApiCredentials('new-client','new-test-value'),'failed')
  assert.equal(env.prefs.data.get('api_update_pending'),true)
  assert.equal(store.getSnapshot().apiConfigured,false)
  const reboot=createEnv()
  for(const [k,v] of env.prefs.data) reboot.setPref(k,v)
  reboot.core.identity=env.core.identity
  for(const [k,v] of env.asset.store) reboot.asset.store.set(k,v)
  const next=await bootSignedIn(reboot)
  await connectStore(reboot,next)
  assert.equal(next.getSnapshot().connection,2)
  assert.ok(!next.getSnapshot().apiConfigured)
  assert.equal(next.getSnapshot().apiIssue,'binding_required')
  const mixed=next.apiClientId==='old-client' && next.apiClientSecret==='new-test-value'
  assert.ok(!(next.getSnapshot().apiConfigured && mixed),'configured='+next.getSnapshot().apiConfigured+' mixed='+mixed)
})
check('N10 扩展收到跨进程回拨后的主动断开应能交接',async()=>{
  const env=createEnv()
  env.core.inProcess.phase='warm'
  const Ext=env.load('entry/src/main/ets/vpnextension/VpnExtensionAbility.ets').default
  const ext=new Ext()
  await ext.onCreate({parameters:{ymesh_hostname:'host-a'}})
  const old='connect.previousui-1-'+env.clock.now.toString(36)
  ext.noteIncoming(old,'connect')
  assert.equal(await ext.handleCommand('connect 100.64.0.5 host-a',old),'OK')
  const inspect=await ext.handleCommand('inspect','newui-0-0')
  assert.ok(inspect.startsWith('OK '))
  const current='disc.newui-1-'+(env.clock.now-5000).toString(36)
  ext.noteIncoming(current,'disconnect')
  const result=await ext.handleCommand('disconnect',current)
  assert.equal(result,'OK','disconnect='+result+' destroys='+env.vpn.destroys)
})
check('N11 disconnect 与 onDestroy 并发时应共享同一清理操作',async()=>{
  const env=createEnv()
  env.core.inProcess.phase='warm'
  const Ext=env.load('entry/src/main/ets/vpnextension/VpnExtensionAbility.ets').default
  const ext=new Ext()
  await ext.onCreate({parameters:{ymesh_hostname:'host-a'}})
  const op=env.load('entry/src/main/ets/common/OpId.ets').newOperationId
  const id=op('connect')
  ext.noteIncoming(id,'connect')
  assert.equal(await ext.handleCommand('connect 100.64.0.5 host-a',id),'OK')
  const gate=env.deferred()
  env.vpn.destroyImpl=()=>gate.promise
  const disc=op('disc')
  ext.noteIncoming(disc,'disconnect')
  const pending=ext.handleCommand('disconnect',disc)
  await env.flush()
  assert.equal(env.vpn.destroys,1)
  const destroyed=ext.onDestroy()
  await env.flush()
  gate.resolve()
  await Promise.all([pending,destroyed])
  assert.ok(env.vpn.destroys===1 && env.core.detachCalls===1,'destroy='+env.vpn.destroys+' detach='+env.core.detachCalls)
})
check('N12 原生退出成功而偏好全拒写后，重启不得复活旧会话',async()=>{
  const {env,store}=await setup()
  env.prefs.failAllPuts=true
  assert.equal(await store.signOut(),false)
  assert.equal(env.core.logoutCalls,1)
  const reboot=createEnv()
  for(const [k,v] of env.prefs.data) reboot.setPref(k,v)
  const next=await bootSignedIn(reboot)
  assert.ok(!next.getSnapshot().account,'oldAccountRestored='+!!next.getSnapshot().account+' warmStarts='+reboot.vpn.startCalls.length)
})
check('N13 新地址写入后节点写失败，重启不得直接使用混合缓存',async()=>{
  const env=makeSignedInEnv({addressNode:'old-node'})
  const store=await bootSignedIn(env)
  env.prefs.failPutKeys.add('tun_address_node')
  await store.saveAddressOwnership('100.64.0.99','alice@example.test','tailnet.test.ts.net','new-node')
  const reboot=createEnv()
  for(const [k,v] of env.prefs.data) reboot.setPref(k,v)
  reboot.core.identity=env.core.identity
  reboot.rpc.auto=()=> 'OK'
  const next=await bootSignedIn(reboot)
  next.setConnected(true)
  await reboot.flush()
  assert.ok(next.getSnapshot().account)
  const used=reboot.commandsOf('connect 100.64.0.99 ').length
  assert.ok(!used,'oldNode='+(reboot.prefs.data.get('tun_address_node')==='old-node')+' usedNewAddress='+used)
})
check('N14 UI 接管存活会话但自动重连关闭，地址更换后也应重建',async()=>{
  const env=makeSignedInEnv({autoReconnect:false})
  const mount='connect.testnonce-1-abc'
  env.setFileStatus(confirmStatus(env,mount))
  env.rpc.auto=e=>e.command==='inspect'?'OK '+mount+' 100.64.0.5 ymesh-test':'OK'
  const store=await bootSignedIn(env)
  assert.equal(store.getSnapshot().connection,2)
  await env.advance(500)
  const newStatus=confirmStatus(env,mount,{ipv4:'100.64.0.99'})
  newStatus.selfNode.ipv4=newStatus.ipv4
  env.setFileStatus(newStatus)
  await env.advance(2000)
  assert.ok(env.commandsOf('connect 100.64.0.99 ').length>0,'disconnect='+env.commandsOf('disconnect').length+' reconnect='+env.commandsOf('connect ').length+' state='+store.getSnapshot().connection)
})
check('N15 原会话排队中的保存不能在换号后绑定到新账号',async()=>{
  const {env,store}=await setup()
  const gate=env.deferred()
  env.asset.addHook=(_,value)=>value==='first-test-value'?gate.promise:undefined
  const first=store.setApiCredentials('first-client','first-test-value')
  await env.flush()
  const second=store.setApiCredentials('queued-client','queued-test-value')
  const update=confirmStatus(env,store.activeOpId,{loginName:'bob@example.test',tailnet:'second.test.ts.net'})
  update.selfNode.tailnet=update.tailnet
  env.setFileStatus(update)
  await env.advance(1200)
  assert.ok(store.getSnapshot().account?.loginName===update.loginName)
  gate.resolve()
  const results=await Promise.all([first,second])
  const bound=env.prefs.data.get('api_binding')===update.loginName+'|'+update.tailnet &&
    env.prefs.data.get('api_client_id')==='queued-client'
  assert.ok(!bound,'results='+results+' queuedBoundToNewAccount='+bound)
})

function validResponse() {
  return {id:'98765',nodeId:peer.id,connectedToControl:false,lastSeen:'2025-12-01T00:00:00Z'}
}

for(const [label,presence,expected] of [
  ['N16 预检后收到完整离线列表只提交一次','offline','ok'],
  ['N17 预检后对端上线中止删除','online','online'],
  ['N18 预检后对端状态未知中止删除','unknown','unknown']
]) check(label,async()=>{
  const {env,store}=await setup()
  const calls=httpStub(env,validResponse)
  const pending=store.deleteDevice(peer.id)
  await env.advance(100)
  assert.deepEqual(calls,['POST','GET'])
  assert.equal(env.commandsOf('refresh').length,1)
  env.setFileStatus(confirmStatus(env,store.activeOpId,{peers:[{...peer,status:presence}]}))
  await env.advance(300)
  assert.equal(await pending,expected)
  assert.deepEqual(calls,expected==='ok'?['POST','GET','DELETE']:['POST','GET'])
})

check('N19 资料查询失败即使保留显示名称也撤销管理权限',async()=>{
  const {env,store}=await setup()
  env.setFileStatus(confirmStatus(env,store.activeOpId,{peers:[peer],profileVerified:false}))
  await env.advance(1200)
  assert.equal(store.getSnapshot().apiConfigured,false)
  assert.equal(await store.setApiCredentials('new','value'),'not_verified')
  assert.notEqual(await store.deleteDevice(peer.id),'ok')
  assert.equal(env.http.requests.length,0)
})

check('N20 缺地址刷新返回另一账号不得启动 VPN',async()=>{
  const env=makeSignedInEnv({tunAddress:''})
  const store=await bootSignedIn(env)
  env.setCoreStatus(confirmStatus(env,'',{loginName:'other@example.test'}))
  store.setConnected(true)
  await env.advance(500)
  assert.equal(env.core.loginStarts.length,1)
  assert.equal(env.commandsOf('connect ').length,0)
  assert.equal(store.getSnapshot().account.loginName,'alice@example.test')
  assert.ok(env.core.stopAndWaitCalls>0)
})

check('N21 登录框消失取消密钥登录，迟到授权不得触发交接',async()=>{
  const env=createEnv()
  const store=await bootSignedIn(env)
  // Deliberately invalid outside the local test double. No provider credential is used.
  const login=store.signInWithAuthKey('tskey-auth-<N21>')
  await env.flush()
  assert.equal(env.core.loginStarts.length,1)
  store.cancelAuthKeyLogin()
  env.setCoreStatus(confirmStatus(env,''))
  await env.advance(500)
  assert.equal((await login).ok,false)
  assert.equal(store.getSnapshot().loginStage,0)
  assert.equal(env.commandsOf('connect ').length,0)
  assert.ok(env.core.stopAndWaitCalls>0)
})

async function extension() {
  const env=createEnv()
  env.core.inProcess.phase='warm'
  const Ext=env.load('entry/src/main/ets/vpnextension/VpnExtensionAbility.ets').default
  const ext=new Ext()
  await ext.onCreate({parameters:{ymesh_hostname:'host-a'}})
  const op=env.load('entry/src/main/ets/common/OpId.ets').newOperationId
  const send=(command)=>{
    const head=command.split(' ')[0]
    const id=op(head)
    ext.noteIncoming(id,head)
    return ext.handleCommand(command,id)
  }
  return {env,ext,send}
}
const connect='connect 100.64.0.5 host-a'

check('N22 创建超时不交付 fd，迟到创建只回收一次',async()=>{
  const {env,send}=await extension()
  const gate=env.deferred()
  env.vpn.createImpl=()=>gate.promise
  const task=send(connect)
  await env.advance(13000)
  assert.equal(await task,'ERR:timeout')
  assert.notEqual(await send(connect),'OK')
  assert.equal(env.vpn.creates.length,1)
  gate.resolve(42)
  await env.flush()
  assert.equal(env.vpn.destroys,1)
  assert.equal(env.core.attachCalls.length,0)
  env.vpn.createImpl=null
  assert.equal(await send(connect),'OK')
  assert.equal(await send('disconnect'),'OK')
})

check('N23 销毁超时后重试加入同一销毁任务',async()=>{
  const {env,send}=await extension()
  assert.equal(await send(connect),'OK')
  const gate=env.deferred()
  env.vpn.destroyImpl=()=>gate.promise
  const pending=send('disconnect')
  await env.advance(6000)
  assert.equal(await pending,'ERR:destroy')
  const retry=send('disconnect')
  await env.flush()
  gate.resolve()
  assert.equal(await retry,'OK')
  assert.equal(env.vpn.destroys,1)
  assert.equal(env.core.detachCalls,1)
})

check('N24 连续 20 轮挂载和断开，每轮只释放自己的连接',async()=>{
  const {env,send}=await extension()
  for(let i=0;i<20;i++) {
    assert.equal(await send(connect),'OK')
    assert.equal(await send('disconnect'),'OK')
    assert.equal(env.vpn.destroys,i+1)
    assert.equal(env.core.detachCalls,i+1)
  }
  assert.equal(new Set(env.core.attachCalls.map(a=>a.session)).size,20)
})

check('N25 原生清理标记优先于有效的登录偏好',async()=>{
  const env=makeSignedInEnv({autoReconnect:true})
  env.core.identity.phase='cleanup'
  const store=await bootSignedIn(env)
  assert.equal(store.getSnapshot().account,null)
  assert.equal(store.getSnapshot().cleanupPending,true)
  assert.equal(env.vpn.startCalls.length,0)
})

check('N26 账号相同但节点与存活会话不符时不得接管',async()=>{
  const env=makeSignedInEnv({addressNode:'local-node'})
  const mount='connect.oldnonce-1-abc'
  env.setFileStatus(confirmStatus(env,mount))
  env.rpc.auto=e=>e.command==='inspect'?'OK '+mount+' 100.64.0.5 ymesh-test':'OK'
  const store=await bootSignedIn(env)
  await env.advance(6000)
  assert.notEqual(store.getSnapshot().connection,2)
  assert.equal(env.commandsOf('disconnect').length,0)
  assert.equal(env.commandsOf('connect ').length,0)
  store.setConnected(false)
  await env.flush()
  assert.equal(env.commandsOf('disconnect').length,1)
})

check('N27 挂载等待期间取消，首次原生卸载失败必须保留重试责任',async()=>{
  const {env,send,ext}=await extension()
  const gate=env.deferred()
  env.core.attachImpl=()=>gate.promise
  env.core.detachResult=0
  const pending=send(connect)
  await env.flush()
  assert.equal(env.core.attachCalls.length,1)
  const id=env.load('entry/src/main/ets/common/OpId.ets').newOperationId('disc')
  ext.noteIncoming(id,'disconnect')
  gate.resolve(1)
  assert.equal(await pending,'ERR:detach')
  env.core.detachResult=1
  assert.equal(await ext.handleCommand('disconnect',id),'OK')
  assert.equal(env.core.detachCalls,2)
  assert.equal(env.vpn.destroys,1)
})

check('N28 非法密钥不会降级为浏览器登录',async()=>{
  const env=createEnv()
  const store=await bootSignedIn(env)
  for(const key of ['tskey-auth-', 'tskey-auth-a b','tskey-auth-'+ 'a'.repeat(1024)]) {
    assert.equal((await store.signInWithAuthKey(key)).message,'format')
  }
  assert.equal(env.core.loginStarts.length,0)
})
