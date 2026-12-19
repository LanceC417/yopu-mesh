export const REPO_URL = 'https://github.com/LanceC417/yopu-mesh'

export const NAV_ITEMS = [
  { href: '#account', label: '登录与归属' },
  { href: '#concept', label: '定位' },
  { href: '#design', label: '设计语言' },
  { href: '#scope', label: '边界与路线' },
  { href: '#faq', label: '常见问题' },
]

export const PRINCIPLES = [
  { num: '01', title: '只有你能访问', text: '网络归属于你的 tailnet。没有获得授权的成员，就没有入口；不需要把设备暴露给公众。' },
  { num: '02', title: '设备彼此抵达', text: '像在同一个房间里传东西：手机找得到 NAS，电脑找得到平板。设备之间有自己的地址，不必向公众敞开。' },
  { num: '03', title: '不改变上网方式', text: '它只把你的设备连进同一张私人网络，不替你决定如何访问互联网。第一版不提供 Exit Node，鸿蒙同一时间也只允许一个系统 VPN。' },
]

export const SCOPE_IN = [
  { title: '浏览器授权 / auth key 登录', text: '浏览器授权走 Tailscale 官方标准流程，密码只进官方页面；也支持 auth key。' },
  { title: '连接开关与清晰状态', text: '已连接、连接中、未连接，一眼看懂当前发生了什么。' },
  { title: '设备列表', text: '在线状态、100.x 地址、延迟，以及一键复制 IP。' },
  { title: '自动重连与后台保活', text: '网络波动后自己回来，切到后台也尽量保持连接。' },
  { title: '原生 ArkUI 界面', text: '官方风格、简洁克制、自适应布局。' },
]

export const SCOPE_OUT = [
  { title: 'Exit Node / 出口节点', tag: '跟随上游' },
  { title: 'MagicDNS / Split DNS', tag: '跟随上游' },
  { title: 'Taildrop / Taildrive', tag: '第一版不做' },
  { title: '子网路由 / 自定义 DERP', tag: '第一版不做' },
  { title: '独立 YOPU 账号 / 自建控制面', tag: '不提供' },
  { title: '自研核心引擎', tag: '永远不碰' },
]

export const ROADMAP = [
  { phase: 'PHASE 01 · 已完成', title: '立项 · 定名', state: 'is-done', text: 'YOPU组网 / YMesh 立项，定位为基于 tailscale-rs 的鸿蒙原生客户端。' },
  { phase: 'PHASE 02 · 下一步', title: '可行性 1a · socket 层', state: 'is-next', text: '编译通过，最小壳登录 tailnet、socket 层 ping 通 NAS，并摸清登录认证归属。' },
  { phase: 'PHASE 03 · 规划', title: '可行性 1b · TUN 桥接', state: '', text: 'VPN Extension 的 TUN fd 与 rs socket 层桥通。任一级卡住超过一周，暂停复盘。' },
  { phase: 'PHASE 04 · 规划', title: 'MVP', state: '', text: '登录、连接状态、设备列表、自动重连、后台保活，加上克制的原生界面。' },
  { phase: 'PHASE 05 · 长期', title: '查漏补缺', state: '', text: '按上游进度做薄适配或提 PR，不抢在官方前面自研核心能力。' },
]

export const NOTICES = [
  { title: '上游仍在路上', text: 'tailscale-rs 尚未完成，加密未经审计；NAT 穿透仍在完善，可能回退 DERP 中继。不要用于生产环境或敏感场景。' },
  { title: '一个系统，一个 VPN', text: '鸿蒙同一时间只允许一个系统级 VPN。与 clashh 同机时，用哪个开哪个。' },
  { title: '非官方，也不冒充官方', text: '与 Tailscale, Inc. 无关联。产品名与图标不使用其商标元素；兼容的是 Tailscale 网络，认准的上游只有 tailscale/tailscale-rs。' },
  { title: '先开源，不急着上架', text: '个人开发者拿不到《增值电信业务经营许可证》，系统级 VPN 应用上架有被拒风险。先在 GitHub 开源发布，应用市场暂不作为目标。' },
]

export const FAQS = [
  { q: 'YMesh 和 Tailscale 是什么关系？', a: 'YMesh（YOPU组网）是非官方、个人开源的鸿蒙原生客户端，基于官方 tailscale-rs 构建，兼容 Tailscale 网络。它不是 Tailscale 官方产品，与 Tailscale, Inc. 无关联，也不重造官方核心引擎。', open: true },
  { q: '只接受 Tailscale 账号登录吗？要用什么账号？', a: '只使用 Tailscale 网络里的身份凭证，没有独立的 YOPU 账号。浏览器授权需要已有的 Tailscale 账号；auth key 是管理员在 Tailscale 管理台创建的预授权凭证，设备凭它加入对应的 tailnet，不要求当场登录账号。两种方式加入的都是你已有的 Tailscale 网络。' },
  { q: 'YMesh 会自建协调服务器或独立组网吗？', a: '第一版不会。YMesh 不自建、不运营协调服务器，也不能脱离 Tailscale 网络单独组网。设备通过 Tailscale 的官方流程与协调服务器加入你的 tailnet，身份、成员与权限仍由 Tailscale 管理。' },
  { q: '现在可以下载或安装吗？', a: '还不能。项目刚完成立项与命名，仓库仍是早期骨架；这里的界面是概念预览，使用演示数据，不是已交付功能。后续先以 GitHub 开源发布，应用市场上架不作为目标。' },
  { q: '第一版会有 Exit Node 或 MagicDNS 吗？', a: '不会。这些能力仍在官方 tailscale-rs 的待办清单里。YMesh 第一版只聚焦登录、连接开关、设备列表、自动重连与后台保活；上游补齐后，我们再以薄适配接入，或把通用改进提 PR 回上游。' },
]
