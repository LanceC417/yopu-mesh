export const releaseStatus = () => '开发中，暂未提供公开安装包。'
export const navItems = () => [
  { href: '#concept', label: '能做什么' },
  { href: '#account', label: '怎么连接' },
  { href: '#scope', label: '现在能用吗' },
  { href: '#faq', label: '常见问题' },
]
export const faqs = () => [
  { q: '这是 Tailscale 官方应用吗？', a: '不是。YOPU组网（YMesh）是第三方鸿蒙客户端，与 Tailscale, Inc. 无关联。它使用 Tailscale 的开源 tailscale-rs 项目连接已有的私人网络。' },
  { q: '要注册有谱账号吗？', a: '不用。你需要一个现有的 Tailscale 网络。使用 Tailscale 的浏览器授权，或使用网络管理员提供的加入密钥（auth key）。YOPU组网不运营独立的网络服务。' },
  { q: '家里的设备连上后，我就能打开所有内容吗？', a: '不能。家里的设备要在线、加入同一个网络，并允许你访问。设备也要开启你需要的服务，例如 NAS 文件服务。YOPU组网提供连接，不会替你开启这些服务。' },
  { q: '会影响平时上网或其他 VPN 吗？', a: '当前只路由私人网络的 IPv4 地址（100.64.0.0/10），不会把日常上网改走家里。鸿蒙同时只能使用一个系统 VPN，使用其他 VPN 或代理应用时需要切换。' },
  { q: '能用设备名访问吗？支持哪些高级功能？', a: '可在设备详情查看 MagicDNS 名称，但应用不接管 DNS，不能保证这个名字能直接解析。当前不支持出口节点、IPv6、子网路由、自定义中继、Taildrop 或 Taildrive。' },
  { q: '现在可以下载或长期使用吗？', a: '暂未提供公开安装包，仍在开发测试。底层项目也还在开发，尚未完成独立安全审计。复杂网络下可能通过中继连接；不建议用于生产或敏感场景。' },
]
