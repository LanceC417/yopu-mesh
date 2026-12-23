import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const __filename = fileURLToPath(import.meta.url);
const ROOT = path.resolve(path.dirname(__filename), '../..');
const nodeRequire = createRequire(import.meta.url);

function findTypeScript() {
  const candidates = [
    process.env.YMESH_TS_JS,
    '/Applications/DevEco-Studio.app/Contents/tools/ohpm/node_modules/typescript/lib/typescript.js',
    '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript/lib/typescript.js',
    '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor-ohos-plugin/node_modules/typescript/lib/typescript.js'
  ].filter((item) => item && fs.existsSync(item));
  if (candidates.length > 0) {
    return nodeRequire(candidates[0]);
  }
  try {
    return nodeRequire('typescript');
  } catch (error) {
    throw new Error('TypeScript not found; set YMESH_TS_JS to DevEco typescript.js');
  }
}

const ts = findTypeScript();
const transpileCache = new Map();

function transpile(absPath) {
  if (transpileCache.has(absPath)) {
    return transpileCache.get(absPath);
  }
  const source = fs.readFileSync(absPath, 'utf8');
  const output = ts.transpileModule(source, {
    compilerOptions: {
      target: ts.ScriptTarget.ES2020,
      module: ts.ModuleKind.CommonJS,
      experimentalDecorators: true,
      esModuleInterop: true,
      allowSyntheticDefaultImports: true
    },
    fileName: absPath
  });
  const text = output.outputText;
  transpileCache.set(absPath, text);
  return text;
}

export class Deferred {
  constructor() {
    this.settled = false;
    this.promise = new Promise((resolve, reject) => {
      this.resolve = (value) => {
        if (this.settled) return;
        this.settled = true;
        resolve(value);
      };
      this.reject = (error) => {
        if (this.settled) return;
        this.settled = true;
        reject(error);
      };
    });
  }
}

const HOST_SET_IMMEDIATE = setImmediate;

export function createEnv(options = {}) {
  const env = {
    root: ROOT,
    logs: [],
    toasts: [],
    openedLinks: [],
    linkFail: false,
    windowFail: false,
    errors: []
  };

  // ---------- 可控时钟 ----------
  const clock = {
    now: options.startTime || 1766000000000,
    nextId: 1,
    timers: new Map(),
    heavy: 0
  };
  clock.setTimeout = (fn, delay = 0) => {
    const id = clock.nextId++;
    clock.timers.set(id, { id, fn, due: clock.now + Math.max(0, Number(delay) || 0), interval: -1 });
    return id;
  };
  clock.clearTimeout = (id) => {
    clock.timers.delete(id);
  };
  clock.setInterval = (fn, delay = 0) => {
    const step = Math.max(1, Number(delay) || 0);
    const id = clock.nextId++;
    clock.timers.set(id, { id, fn, due: clock.now + step, interval: step });
    return id;
  };
  clock.clearInterval = (id) => {
    clock.timers.delete(id);
  };
  const flush = async () => {
    await new Promise((resolve) => HOST_SET_IMMEDIATE(resolve));
  };
  const advance = async (ms) => {
    const end = clock.now + ms;
    let guard = 0;
    while (true) {
      await flush();
      if (++guard > 200000) {
        throw new Error('clock advance guard exceeded');
      }
      let best = null;
      for (const timer of clock.timers.values()) {
        if (timer.due <= end) {
          if (best === null || timer.due < best.due || (timer.due === best.due && timer.id < best.id)) {
            best = timer;
          }
        }
      }
      if (best === null) {
        break;
      }
      clock.now = Math.max(clock.now, best.due);
      if (best.interval > 0) {
        best.due = clock.now + best.interval;
      } else {
        clock.timers.delete(best.id);
      }
      best.fn();
      await flush();
    }
    clock.now = end;
    await flush();
  };
  env.clock = clock;
  env.flush = flush;
  env.advance = advance;
  env.deferred = () => new Deferred();

  class FakeDate extends Date {
    constructor(...args) {
      if (args.length === 0) {
        super(clock.now);
      } else {
        super(...args);
      }
    }
    static now() {
      return clock.now;
    }
  }

  // ---------- 偏好 ----------
  const prefsCtl = {
    data: new Map(),
    name: '',
    getCalls: 0,
    putCalls: [],
    flushCalls: 0,
    failGet: false,
    failFlush: 0,
    failAllPuts: false,
    failPutKeys: new Set()
  };
  env.prefs = prefsCtl;
  env.setPref = (key, value) => {
    prefsCtl.data.set(key, value);
  };
  const preferencesMock = {
    async getPreferences(context, opts) {
      prefsCtl.name = opts && opts.name ? opts.name : '';
      return {
        async get(key, fallback) {
          prefsCtl.getCalls++;
          if (prefsCtl.failGet) {
            throw new Error('prefs get failed');
          }
          return prefsCtl.data.has(key) ? prefsCtl.data.get(key) : fallback;
        },
        async put(key, value) {
          prefsCtl.putCalls.push({ key, value });
          if (prefsCtl.failAllPuts || prefsCtl.failPutKeys.has(key)) {
            throw new Error('prefs put failed');
          }
          prefsCtl.data.set(key, value);
        },
        async flush() {
          prefsCtl.flushCalls++;
          if (prefsCtl.failFlush > 0) {
            prefsCtl.failFlush--;
            throw new Error('prefs flush failed');
          }
          return true;
        }
      };
    }
  };

  // ---------- 资产库 ----------
  const assetCtl = {
    store: new Map(),
    addCalls: [],
    queryCalls: 0,
    removeCalls: 0,
    failAdd: null,
    failLoadCode: null,
    failRemove: null,
    addHook: null,
    removeHook: null,
    queryHook: null,
    notFoundViaThrow: false
  };
  env.asset = assetCtl;
  const assetTags = {
    ALIAS: 'ALIAS',
    SECRET: 'SECRET',
    ACCESSIBILITY: 'ACCESSIBILITY',
    CONFLICT_RESOLUTION: 'CONFLICT_RESOLUTION',
    RETURN_TYPE: 'RETURN_TYPE'
  };
  const assetMock = {
    Tag: assetTags,
    Accessibility: { DEVICE_FIRST_UNLOCKED: 1 },
    ConflictResolution: { OVERWRITE: 2 },
    ReturnType: { ALL: 1 },
    async add(map) {
      const alias = Buffer.from(map.get(assetTags.ALIAS)).toString('utf8');
      const secret = Buffer.from(map.get(assetTags.SECRET)).toString('utf8');
      assetCtl.addCalls.push({ alias, secret });
      if (assetCtl.addHook) {
        await assetCtl.addHook(alias, secret);
      }
      if (assetCtl.failAdd !== null) {
        const error = new Error('asset add failed');
        error.code = assetCtl.failAdd;
        throw error;
      }
      assetCtl.store.set(alias, new Uint8Array(Buffer.from(secret, 'utf8')));
    },
    async query(map) {
      assetCtl.queryCalls++;
      const alias = Buffer.from(map.get(assetTags.ALIAS)).toString('utf8');
      if (assetCtl.queryHook) {
        await assetCtl.queryHook(alias);
      }
      if (assetCtl.failLoadCode !== null) {
        const error = new Error('asset query failed');
        error.code = assetCtl.failLoadCode;
        throw error;
      }
      if (!assetCtl.store.has(alias)) {
        if (assetCtl.notFoundViaThrow) {
          const error = new Error('asset not found');
          error.code = 24000002;
          throw error;
        }
        return [];
      }
      const value = assetCtl.store.get(alias);
      const item = new Map();
      item.set(assetTags.ALIAS, new Uint8Array(Buffer.from(alias, 'utf8')));
      item.set(assetTags.SECRET, value);
      return [item];
    },
    async remove(map) {
      assetCtl.removeCalls++;
      const alias = Buffer.from(map.get(assetTags.ALIAS)).toString('utf8');
      if (assetCtl.removeHook) {
        await assetCtl.removeHook(alias);
      }
      if (assetCtl.failRemove !== null) {
        const error = new Error('asset remove failed');
        error.code = assetCtl.failRemove;
        throw error;
      }
      if (!assetCtl.store.has(alias) && assetCtl.notFoundViaThrow) {
        const error = new Error('asset not found');
        error.code = 24000002;
        throw error;
      }
      assetCtl.store.delete(alias);
    }
  };

  // ---------- 原生活动内核 NAPI ----------
  const emptyStatus = () => ({
    phase: 'idle',
    authUrl: '',
    error: '',
    ipv4: '',
    hostname: '',
    tailnet: '',
    loginName: '',
    displayName: '',
    avatarUrl: '',
    selfNode: null,
    peers: [],
    cached: false,
    session: '',
    attached: false,
    stale: false,
    updatedAtMs: 0,
    heartbeatMs: 0
  });
  const coreCtl = {
    identity: {phase:'missing'},
    inProcess: emptyStatus(),
    fileStatus: emptyStatus(),
    haveFileStatus: false,
    loginStarts: [],
    warmStarts: [],
    attachCalls: [],
    detachCalls: 0,
    stopCalls: 0,
    stopAndWaitCalls: 0,
    refreshCalls: 0,
    backupCalls: 0,
    restoreCalls: 0,
    logoutCalls: 0,
    forgetCalls: 0,
    backupResult: 1,
    restoreResult: 1,
    logoutResult: 1,
    stopAndWaitResult: 1,
    attachResult: 1,
    detachResult: 1,
    backupHook: null,
    restoreHook: null,
    logoutHook: null,
    stopAndWaitHook: null,
    refreshHook: null
  };
  env.core = coreCtl;
  env.setCoreStatus = (partial) => {
    Object.assign(coreCtl.inProcess, partial);
  };
  env.setFileStatus = (partial) => {
    coreCtl.haveFileStatus = true;
    coreCtl.fileStatus = Object.assign(emptyStatus(), partial);
  };
  env.clearFileStatus = () => {
    coreCtl.haveFileStatus = false;
    coreCtl.fileStatus = emptyStatus();
  };
  const coreMock = {
    version() {
      return 'test-core';
    },
    loginStart(dataDir, authKey, hostname) {
      coreCtl.loginStarts.push({ dataDir, authKey, hostname });
    },
    warmStart(dataDir, hostname) {
      coreCtl.warmStarts.push({ dataDir, hostname });
    },
    attachTun(fd, session) {
      coreCtl.attachCalls.push({ fd, session });
      if (typeof coreCtl.attachImpl === 'function') {
        return coreCtl.attachImpl(fd, session);
      }
      return coreCtl.attachResult;
    },
    detachTun() {
      coreCtl.detachCalls++;
      if (typeof coreCtl.detachImpl === 'function') {
        return coreCtl.detachImpl();
      }
      return coreCtl.detachResult;
    },
    identityStatus() { return JSON.stringify(coreCtl.identity); },
    async warmStartAsync(...args) { this.warmStart(...args); return 1; },
    async loginStartAsync(...args) { this.loginStart(...args); return 1; },
    async detachTunAsync() { return this.detachTun(); },
    async attachTunAsync(...args) { return this.attachTun(...args); },
    readStatusFile() {
      if (!coreCtl.haveFileStatus) {
        return '';
      }
      return JSON.stringify(coreCtl.fileStatus);
    },
    status() {
      return JSON.stringify(coreCtl.inProcess);
    },
    refreshNow() {
      coreCtl.refreshCalls++;
      if (typeof coreCtl.refreshHook === 'function') {
        return coreCtl.refreshHook();
      }
      return 1;
    },
    stop() {
      coreCtl.stopCalls++;
    },
    stopAndWait() {
      coreCtl.stopAndWaitCalls++;
      return coreCtl.stopAndWaitResult;
    },
    stopAndWaitAsync() {
      coreCtl.stopAndWaitCalls++;
      if (coreCtl.stopAndWaitHook) {
        return Promise.resolve(coreCtl.stopAndWaitHook()).then((value) => (value === false || value === 0 ? 0 : 1));
      }
      return Promise.resolve(coreCtl.stopAndWaitResult);
    },
    logout(dataDir) {
      coreCtl.logoutCalls++;
      return coreCtl.logoutResult;
    },
    backupIdentity(dataDir) {
      return 0;
    },
    restoreIdentity(dataDir) {
      return 0;
    },
    backupIdentityAsync(dataDir) {
      coreCtl.backupCalls++;
      if (coreCtl.backupHook) {
        return Promise.resolve(coreCtl.backupHook(dataDir));
      }
      return Promise.resolve(coreCtl.backupResult);
    },
    restoreIdentityAsync(dataDir) {
      coreCtl.restoreCalls++;
      if (coreCtl.restoreHook) {
        return Promise.resolve(coreCtl.restoreHook(dataDir));
      }
      return Promise.resolve(coreCtl.restoreResult);
    },
    forgetIdentityAsync(dataDir) {
      coreCtl.forgetCalls++;
      if (coreCtl.logoutHook) return Promise.resolve(coreCtl.logoutHook(dataDir));
      return Promise.resolve(coreCtl.logoutResult);
    },
    logoutAsync(dataDir) {
      coreCtl.logoutCalls++;
      if (coreCtl.logoutHook) {
        return Promise.resolve(coreCtl.logoutHook(dataDir));
      }
      return Promise.resolve(coreCtl.logoutResult);
    }
  };

  // ---------- 套接字（CoreRpc 客户端 + 扩展服务端替身） ----------
  const rpcCtl = {
    connectFails: false,
    connectError: 'connect failed',
    connectCalls: [],
    commands: [],
    clients: [],
    auto: null,
    onSend: null,
    handleConnect: null
  };
  env.rpc = rpcCtl;
  const makeClient = (address) => {
    const client = {
      address,
      listeners: { message: [], close: [] },
      closed: false,
      async connect() {
        rpcCtl.connectCalls.push(address);
        if (rpcCtl.handleConnect) {
          await rpcCtl.handleConnect(client, address);
          return;
        }
        if (rpcCtl.connectFails) {
          throw new Error(rpcCtl.connectError);
        }
      },
      on(event, cb) {
        if (this.listeners[event]) this.listeners[event].push(cb);
      },
      off(event, cb) {
        if (!this.listeners[event]) return;
        if (cb === undefined) {
          this.listeners[event] = [];
        } else {
          this.listeners[event] = this.listeners[event].filter((fn) => fn !== cb);
        }
      },
      async send(payload) {
        const text = Buffer.from(payload.data).toString('utf8');
        if (this.closed) {
          throw new Error('socket closed');
        }
        if (rpcCtl.onSend) {
          await rpcCtl.onSend(client, text);
          return;
        }
        for (const raw of text.split('\n')) {
          if (!raw) continue;
          const first = raw.indexOf(' ');
          const second = raw.indexOf(' ', first + 1);
          const entry = {
            client,
            id: raw.substring(0, first),
            opId: raw.substring(first + 1, second),
            command: raw.substring(second + 1),
            reply: (replyText) => {
              client.emitMessage(entry.id + ' ' + replyText + '\n');
            }
          };
          rpcCtl.commands.push(entry);
          let replied = false;
          if (rpcCtl.auto) {
            const result = rpcCtl.auto(entry);
            if (typeof result === 'string') {
              replied = true;
              entry.reply(result);
            } else if (result && typeof result.then === 'function') {
              replied = true;
              result.then((value) => {
                if (typeof value === 'string') entry.reply(value);
              }).catch(() => {});
            }
          }
          if (!replied && entry.command === 'inspect') {
            entry.reply('IDLE');
          }
        }
      },
      async close() {
        this.closed = true;
      },
      emitMessage(text) {
        const bytes = new Uint8Array(Buffer.from(text, 'utf8'));
        for (const cb of this.listeners.message.slice()) {
          cb({ message: bytes });
        }
      },
      emitClose() {
        this.closed = true;
        for (const cb of this.listeners.close.slice()) {
          cb();
        }
      }
    };
    rpcCtl.clients.push(client);
    return client;
  };
  const fakeSocket = {
    constructLocalSocketInstance() {
      return {
        on() {},
        off() {},
        async connect(opts) {
          const inner = makeClient(opts.address.address);
          Object.assign(this, {
            _inner: inner
          });
          // 重新绑定真实 client 实现
          this.on = inner.on.bind(inner);
          this.off = inner.off.bind(inner);
          this.send = inner.send.bind(inner);
          this.close = inner.close.bind(inner);
          this.emitMessage = inner.emitMessage.bind(inner);
          this.emitClose = inner.emitClose.bind(inner);
          this.listeners = inner.listeners;
          this.closed = inner.closed;
          await inner.connect();
        }
      };
    },
    constructLocalSocketServerInstance() {
      return {
        handlers: {},
        on(event, cb) {
          this.handlers[event] = cb;
        },
        off(event) {
          delete this.handlers[event];
        },
        async listen() {},
        async close() {}
      };
    }
  };
  env.emitRpcCommand = (entry, replyText) => {
    entry.reply(replyText);
  };

  // ---------- 管理 API HTTP ----------
  const httpCtl = {
    requests: [],
    destroyed: 0,
    impl: null
  };
  env.http = httpCtl;
  const httpMock = {
    RequestMethod: { POST: 'POST', DELETE: 'DELETE', GET: 'GET' },
    HttpDataType: { STRING: 0 },
    createHttp() {
      return {
        async request(url, opts) {
          httpCtl.requests.push({ url, opts });
          if (httpCtl.impl) {
            return await httpCtl.impl(url, opts);
          }
          return { responseCode: 200, result: '{}' };
        },
        destroy() {
          httpCtl.destroyed++;
        }
      };
    }
  };

  // ---------- VPN 扩展能力 ----------
  const vpnCtl = {
    startCalls: [],
    stopCalls: [],
    creates: [],
    destroys: 0,
    observers: [],
    startImpl: null,
    stopImpl: null,
    createImpl: null,
    destroyImpl: null,
    fd: 42,
    observerCreateResult: 'ok'
  };
  env.vpn = vpnCtl;
  const codeError = (code, message) => {
    const error = new Error(message || ('vpn code ' + code));
    error.code = code;
    return error;
  };
  const vpnExtensionMock = {
    async startVpnExtensionAbility(want) {
      vpnCtl.startCalls.push(want);
      let result = 'ok';
      if (vpnCtl.startImpl) {
        result = await vpnCtl.startImpl(want);
      }
      if (result === 'ok') return;
      if (result === 'denied') throw codeError(2203001, 'denied');
      if (result === 'occupied') throw codeError(2203002, 'occupied');
      throw codeError(123456, 'failed');
    },
    async stopVpnExtensionAbility(want) {
      vpnCtl.stopCalls.push(want);
      let result = 'ok';
      if (vpnCtl.stopImpl) {
        result = await vpnCtl.stopImpl(want);
      }
      if (result === 'ok') return;
      if (result === 'missing') throw codeError(16000001, 'not exist');
      throw codeError(123456, 'failed');
    },
    createVpnConnection(context) {
      const connection = {
        async create(config) {
          vpnCtl.creates.push(config);
          if (vpnCtl.createImpl) {
            return await vpnCtl.createImpl(config);
          }
          return vpnCtl.fd;
        },
        async destroy() {
          vpnCtl.destroys++;
          if (vpnCtl.destroyImpl) {
            await vpnCtl.destroyImpl();
          }
        }
      };
      return connection;
    },
    createVpnObserver() {
      if (vpnCtl.observerCreateResult === 'throw') {
        throw codeError(801, 'unavailable');
      }
      const observer = {
        callback: null,
        onAuthorizationResult(cb) {
          this.callback = cb;
        },
        offAuthorizationResult() {
          this.offCalls = (this.offCalls || 0) + 1;
        }
      };
      vpnCtl.observers.push(observer);
      return observer;
    }
  };
  class VpnExtensionAbilityMock {
    constructor() {
      this.context = env.context;
    }
  }

  // ---------- 网络监听 ----------
  const netCtl = {
    connections: [],
    handlers: {}
  };
  env.net = netCtl;
  env.emitNetworkEvent = (name) => {
    for (const conn of netCtl.connections) {
      for (const cb of conn.handlers[name] || []) {
        cb();
      }
    }
  };
  const connectionMock = {
    createNetConnection() {
      const conn = {
        registered: false,
        handlers: {},
        register(cb) {
          if (cb) cb(null);
          this.registered = true;
        },
        on(name, cb) {
          if (!this.handlers[name]) this.handlers[name] = [];
          this.handlers[name].push(cb);
        },
        off() {}
      };
      netCtl.connections.push(conn);
      return conn;
    }
  };

  // ---------- 后台任务 ----------
  const bgCtl = {
    startCalls: 0,
    stopCalls: 0,
    active: false,
    taskId: 42,
    listeners: [],
    startImpl: null,
    stopImpl: null,
    getAllImpl: null
  };
  env.bg = bgCtl;
  bgCtl.emitCancel = (info) => {
    const list = bgCtl.listeners.slice();
    for (const cb of list) {
      cb(info);
    }
  };
  const backgroundTaskManagerMock = {
    async startBackgroundRunning(context, types, agent) {
      bgCtl.startCalls++;
      if (bgCtl.startImpl) {
        await bgCtl.startImpl();
      }
      bgCtl.active = true;
      bgCtl.taskId = 42;
      return { notificationId: 1, continuousTaskId: bgCtl.taskId };
    },
    async stopBackgroundRunning(context, taskId) {
      bgCtl.stopCalls++;
      if (bgCtl.stopImpl) {
        await bgCtl.stopImpl();
      }
      bgCtl.active = false;
      bgCtl.taskId = -1;
    },
    async getAllContinuousTasks(context) {
      if (typeof bgCtl.getAllImpl === 'function') {
        return await bgCtl.getAllImpl(context);
      }
      if (!bgCtl.active) {
        return [];
      }
      return [{
        abilityName: 'EntryAbility',
        continuousTaskId: bgCtl.taskId,
        backgroundModes: ['dataTransfer']
      }];
    },
    on(type, callback) {
      if (type === 'continuousTaskCancel') {
        bgCtl.listeners.push(callback);
      }
    },
    off(type, callback) {
      if (type !== 'continuousTaskCancel') return;
      if (!callback) {
        bgCtl.listeners.length = 0;
        return;
      }
      const index = bgCtl.listeners.indexOf(callback);
      if (index >= 0) bgCtl.listeners.splice(index, 1);
    }
  };
  const wantAgentMock = {
    OperationType: { START_ABILITY: 1 },
    WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
    async getWantAgent() {
      return {};
    }
  };

  // ---------- 窗口 / 提示 / 弹窗 ----------
  const windowCtl = { calls: 0 };
  env.window = windowCtl;
  const fakeWindow = {
    setWindowSystemBarProperties() {
      return Promise.resolve();
    },
    getWindowProperties() {
      return { windowRect: { width: 1200, height: 2400 } };
    },
    getWindowAvoidArea() {
      return { topRect: { height: 0 }, bottomRect: { height: 0 } };
    }
  };
  const windowMock = {
    async getLastWindow() {
      windowCtl.calls++;
      if (env.windowFail) {
        throw new Error('no window');
      }
      return {
        getUIContext() {
          return { __ui: true };
        }
      };
    }
  };

  // ---------- 上下文 ----------
  env.context = {
    filesDir: '/data/ymesh-test',
    applicationInfo: { name: 'com.example.ymesh' },
    config: { colorMode: 0 },
    windowStage: {
      getMainWindowSync() {
        return fakeWindow;
      }
    },
    resourceManager: {
      getStringSync(id) {
        return String(id);
      }
    },
    getApplicationContext() {
      return env.context;
    },
    setColorMode() {},
    setLanguage() {},
    async openLink(url) {
      if (env.linkFail) {
        throw new Error('open link failed');
      }
      env.openedLinks.push(url);
    }
  };

  // ---------- 日志 ----------
  const makeLog = (level) => (...args) => {
    const text = args.map((item) => {
      if (item instanceof Error) return item.message;
      return typeof item === 'string' ? item : String(item);
    }).join(' ');
    env.logs.push({ level, text });
  };
  const consoleMock = {
    info: makeLog('info'),
    log: makeLog('log'),
    warn: makeLog('warn'),
    error: makeLog('error'),
    debug: makeLog('debug')
  };

  const utilMock = {
    TextEncoder: class TextEncoder {
      encodeInto(text) {
        return new Uint8Array(Buffer.from(String(text), 'utf8'));
      }
      encode(text) {
        return new Uint8Array(Buffer.from(String(text), 'utf8'));
      }
    },
    TextDecoder: {
      create() {
        return {
          decodeToString(bytes) {
            return Buffer.from(bytes).toString('utf8');
          },
          decode(bytes) {
            return Buffer.from(bytes).toString('utf8');
          }
        };
      }
    },
    Base64Helper: class Base64Helper {
      encodeToStringSync(bytes) {
        return Buffer.from(bytes).toString('base64');
      }
    }
  };
  const urlMock = {
    URL: {
      parseURL(raw) {
        return new URL(raw);
      }
    }
  };

  const appearanceCtl = { colorMode: [], language: [] };
  env.appearance = appearanceCtl;
  env.context.setColorMode = (mode) => appearanceCtl.colorMode.push(mode);
  env.context.setLanguage = (lang) => appearanceCtl.language.push(lang);

  const mocks = {
    '@kit.AbilityKit': {
      common: {},
      ConfigurationConstant: {
        ColorMode: { COLOR_MODE_NOT_SET: -1, COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1 }
      },
      wantAgent: wantAgentMock,
      WantAgent: {}
    },
    '@kit.ArkData': { preferences: preferencesMock },
    '@kit.BasicServicesKit': {
      deviceInfo: {
        marketName: 'Test Phone',
        productModel: 'TestModel',
        brand: 'TestBrand',
        deviceType: 'phone'
      },
      BusinessError: class BusinessError extends Error {
        constructor(code, message) {
          super(message || 'business error');
          this.code = code;
        }
      }
    },
    '@kit.NetworkKit': {
      connection: connectionMock,
      socket: fakeSocket,
      vpnExtension: vpnExtensionMock,
      VpnExtensionAbility: VpnExtensionAbilityMock,
      http: httpMock
    },
    '@kit.ArkUI': { window: windowMock },
    '@kit.ArkTS': { util: utilMock, url: urlMock },
    '@kit.AssetStoreKit': { asset: assetMock },
    '@kit.BackgroundTasksKit': { backgroundTaskManager: backgroundTaskManagerMock },
    '@kit.PerformanceAnalysisKit': {
      hilog: { info() {}, warn() {}, error() {}, debug() {} }
    },
    '@kit.LocalizationKit': {
      i18n: { System: { getSystemLanguage: () => 'zh-CN' } }
    },
    '@kit.CoreFileKit': {
      fileIo: {
        async access() {
          return false;
        },
        async unlink() {}
      }
    },
    'libymeshcore.so': coreMock
  };

  // ---------- 模块加载器 ----------
  const moduleCache = new Map();
  const overrides = new Map();
  const popupStub = {
    showAppToast(uiContext, message) {
      env.toasts.push(message);
    },
    dialogMaterial() {
      return undefined;
    },
    dialogWidth() {
      return '88%';
    },
    showInfoDialog() {},
    showConfirmDialog() {
      return Promise.resolve(false);
    }
  };
  overrides.set(path.join(ROOT, 'entry/src/main/ets/common/Popup.ets'), popupStub);

  function resolveImport(fromAbs, spec) {
    if (spec.startsWith('.')) {
      let target = path.resolve(path.dirname(fromAbs), spec);
      if (!target.endsWith('.ets') && !target.endsWith('.ts') && !target.endsWith('.js')) {
        target += '.ets';
      }
      return target;
    }
    return spec;
  }

  function loadModule(absOrRel) {
    const abs = path.isAbsolute(absOrRel) ? absOrRel : path.join(ROOT, absOrRel);
    if (overrides.has(abs)) {
      return overrides.get(abs);
    }
    if (moduleCache.has(abs)) {
      return moduleCache.get(abs).exports;
    }
    if (!fs.existsSync(abs)) {
      throw new Error('module not found: ' + abs);
    }
    const module = { exports: {} };
    moduleCache.set(abs, module);
    const code = transpile(abs);
    const wrapper = new Function(
      'exports', 'require', 'module', '__filename', '__dirname',
      'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date',
      '$r', 'AppStorage', 'canIUse', 'console', 'Uint8Array', 'TextEncoder', 'TextDecoder',
      code
    );
    const localRequire = (spec) => {
      if (spec === 'libymeshcore.so') return mocks['libymeshcore.so'];
      if (spec.startsWith('@kit.')) {
        if (!mocks[spec]) throw new Error('missing kit mock: ' + spec);
        return mocks[spec];
      }
      const resolved = resolveImport(abs, spec);
      if (overrides.has(resolved)) return overrides.get(resolved);
      return loadModule(resolved);
    };
    const appStorage = new Map();
    const appStorageGlobal = {
      setOrCreate(key, value) {
        appStorage.set(key, value);
      },
      get(key) {
        return appStorage.get(key);
      }
    };
    env.appStorage = appStorage;
    wrapper(
      module.exports,
      localRequire,
      module,
      abs,
      path.dirname(abs),
      clock.setTimeout,
      clock.clearTimeout,
      clock.setInterval,
      clock.clearInterval,
      FakeDate,
      (key) => ({ id: String(key), key: String(key) }),
      appStorageGlobal,
      () => true,
      consoleMock,
      Uint8Array,
      TextEncoder,
      TextDecoder
    );
    return module.exports;
  }
  env.load = loadModule;
  env.overrideModule = (relPath, exportsObj) => {
    overrides.set(path.join(ROOT, relPath), exportsObj);
  };

  // ---------- 测试辅助 ----------
  env.commandsOf = (prefix) => rpcCtl.commands.filter((item) => item.command.startsWith(prefix));
  env.lastCommand = (prefix) => {
    const list = env.commandsOf(prefix);
    return list.length > 0 ? list[list.length - 1] : null;
  };
  env.logText = () => env.logs.map((item) => item.text).join('\n');

  return env;
}

export function makeSignedInEnv(options = {}) {
  const env = createEnv(options);
  env.setPref('signed_in', true);
  env.setPref('session_real', true);
  env.setPref('login_name', options.loginName || 'alice@example.test');
  env.setPref('display_name', options.displayName || 'Alice');
  env.setPref('avatar_url', '');
  env.setPref('tailnet', options.tailnet || 'tailnet.test.ts.net');
  env.setPref('login_method', options.method || 'browser');
  env.setPref('auto_reconnect', options.autoReconnect === true);
  env.setPref('keep_alive', options.keepAlive !== false);
  const accountKey = (options.loginName || 'alice@example.test') + '|' + (options.tailnet || 'tailnet.test.ts.net');
  if (options.tunAddress === undefined) {
    env.setPref('tun_address', '100.64.0.5');
    env.setPref('tun_address_owner', accountKey);
    env.setPref('tun_address_node', options.addressNode || 'self-node-1');
  } else {
    env.setPref('tun_address', options.tunAddress);
    if (options.addressOwner !== undefined) env.setPref('tun_address_owner', options.addressOwner);
    if (options.addressNode !== undefined) env.setPref('tun_address_node', options.addressNode);
  }
  env.setPref('tun_hostname', options.hostname || 'ymesh-test');
  env.core.identity = confirmStatus(env, '', {
    phase: 'valid', loginName: env.prefs.data.get('login_name'), tailnet: env.prefs.data.get('tailnet'),
    ipv4: env.prefs.data.get('tun_address')
  });
  env.core.identity.selfNode.id = options.addressNode || 'self-node-1';
  env.core.identity.selfNode.ipv4 = env.core.identity.ipv4;
  env.core.identity.selfNode.tailnet = env.core.identity.tailnet;
  env.setPref('cleanup_pending', false);
  return env;
}

export function check(condition, message) {
  if (!condition) {
    throw new Error(message || 'assertion failed');
  }
}

export function equal(actual, expected, message) {
  if (actual !== expected) {
    throw new Error((message || 'not equal') + ': expected=' + JSON.stringify(expected) + ' actual=' + JSON.stringify(actual));
  }
}

export function deepEqual(actual, expected, message) {
  const a = JSON.stringify(actual);
  const b = JSON.stringify(expected);
  if (a !== b) {
    throw new Error((message || 'not deep equal') + ': expected=' + b + ' actual=' + a);
  }
}

export function confirmStatus(env, opId, extra = {}) {
  const now = env.clock.now;
  return Object.assign({
    phase: 'authorized',
    profileVerified: true,
    peersSyncedAtMs: extra.updatedAtMs ?? now,
    authUrl: '',
    error: '',
    ipv4: '100.64.0.5',
    hostname: 'ymesh-test',
    tailnet: 'tailnet.test.ts.net',
    loginName: 'alice@example.test',
    displayName: 'Alice',
    avatarUrl: '',
    cached: false,
    session: opId,
    attached: true,
    stale: false,
    updatedAtMs: now,
    heartbeatMs: now,
    selfNode: {
      id: 'self-node-1',
      hostname: 'ymesh-test',
      dnsName: 'ymesh-test.tailnet.test.ts.net',
      ipv4: extra.ipv4 ?? '100.64.0.5',
      ipv6: '',
      status: 'online',
      lastSeen: '',
      keyExpiry: '',
      tailnet: extra.tailnet ?? 'tailnet.test.ts.net',
      latencyMs: 12
    },
    peers: extra.peers || []
  }, extra, { updatedAtMs: extra.updatedAtMs === undefined ? now : extra.updatedAtMs, heartbeatMs: extra.heartbeatMs === undefined ? now : extra.heartbeatMs });
}

export async function bootSignedIn(env, options = {}) {
  const store = env.load('entry/src/main/ets/engine/MeshStore.ets').MeshStore.getInstance();
  await store.init(env.context);
  return store;
}

export async function connectStore(env, store, options = {}) {
  const account = {
    loginName: options.loginName || 'alice@example.test',
    tailnet: options.tailnet || 'tailnet.test.ts.net',
    displayName: 'Alice',
    ipv4: options.ipv4 || '100.64.0.5',
    hostname: options.hostname || 'ymesh-test'
  };
  const prevAuto = env.rpc.auto;
  env.rpc.auto = (entry) => {
    if (entry.command.startsWith('connect ')) {
      const status = confirmStatus(env, entry.opId, {
        ipv4: account.ipv4,
        hostname: account.hostname,
        loginName: account.loginName,
        tailnet: account.tailnet,
        peers: options.peers || []
      });
      env.setFileStatus(status);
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
  // 刷新一次状态，确保确认流程完成。
  await env.advance(300);
  return store.getSnapshot();
}

export async function runSuite(name, cases) {
  let passed = 0;
  const failures = [];
  for (const item of cases) {
    try {
      await item.fn();
      passed++;
      console.log('PASS [' + name + '] ' + item.name);
    } catch (error) {
      failures.push({ name: item.name, error });
      console.log('FAIL [' + name + '] ' + item.name + ' :: ' + (error && error.message ? error.message : String(error)));
    }
  }
  console.log('SUMMARY [' + name + '] passed=' + passed + ' failed=' + failures.length);
  for (const failure of failures) {
    console.log('DETAIL [' + failure.name + ']\n' + (failure.error && failure.error.stack ? failure.error.stack : String(failure.error)));
  }
  return failures.length;
}