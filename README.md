# YOPU组网 / YMesh

把你的设备组成只有你能访问的私人网络。

YMesh 是基于官方 [tailscale-rs](https://github.com/tailscale/tailscale-rs) 的 HarmonyOS 原生客户端，聚焦 rs 引擎在鸿蒙端的落地：桥接层、NAPI、ArkUI 原生体验与系统能力接入。不重造官方正在实现的核心引擎。

> 兼容 Tailscale 网络的第三方鸿蒙客户端，非官方出品。Tailscale 是 Tailscale Inc. 的商标。
>
> 实验性质：tailscale-rs 官方定位为 work-in-progress library，加密未经审计，请勿用于生产环境或敏感场景。

## 当前状态

已跑通止损门两级并在真机（HarmonyOS VOL-AL00）完成 MVP 核心闭环：

- **内核与数据面**：tailscale-rs 在鸿蒙 arm64 编译运行；HarmonyOS VPN Extension 创建 TUN，raw TUN overlay 桥接进 rs 数据面（仅接管 100.64.0.0/10）。
- **登录**：浏览器授权（系统浏览器打开官方页面，等待卡片只展示授权域名）与 auth key 两种方式；节点密钥仅保存在应用私有目录（0600）。
- **连接与断开**：开关关闭 = 本机在 tailnet 离线（关闭控制面连接），其他设备保留真实在线状态；客户端无法消除控制面离线传播的 10–15 秒延迟。
- **全预热与快速重连**：VPN 扩展进程预热内核（控制面连接能力、DERP、路径与隧道会话），空闲态保持离线；挂载 TUN 后数据面立即接管并重新上线注册。重连后真实数据可达约 0.4 秒（取决于网络与对端路径，非保证值）。
- **界面**：设备列表（本机/在线状态/延迟/MagicDNS 名）、设备详情与复制、设置（主题、语言、连接选项、引擎状态、API 凭据、身份备份/恢复）、关于与声明；中英双语、深浅色。
- **设备管理**：Tailscale API OAuth Client（devices:core）删除离线设备、修改设备名称（同步真实 MagicDNS 名称），Secret 存入系统加密资产库，保存不可用时失败并保留既有已验证凭据，不降级为明文偏好存储。
- **身份备份/恢复**：备份文件含节点私钥，界面有明确风险提示与二次确认；恢复前停稳内核、校验备份内容并清理旧状态与 netmap 缓存。
- **退出登录与机器身份**：等待扩展内核停稳后删除节点密钥、身份备份、状态/设备缓存与调试日志。v0.1.1 将随机生成的机器私钥单独保存在鸿蒙本机加密资产库（禁止跨设备同步），普通退出后仍须重新登录授权；登录页及设置提供明确的“清除本机组网身份”入口。卸载重装后尝试复用机器密钥，是否沿用服务端节点 ID/IP 以真机验证为准。

## 已知边界与风险

- tailscale-rs 尚未完成、加密未经审计，NAT 穿透仍在完善，可能回退 DERP 中继。
- 鸿蒙同一时间只允许一个系统 VPN；与 ClashH 等 VPN 应用同机时，用哪个开哪个。
- 应用只路由 `100.64.0.0/10`，不做 Exit Node、Taildrop、DNS 接管与 IPv6 接管；MagicDNS 名仅作展示。
- 控制面离线传播延迟属服务端行为，客户端无主动下线 API。
- 系统级 VPN 资质：上架应用市场前需自行确认资质要求。

## 技术路线

- ArkTS UI + HarmonyOS VPN Extension
- Rust 核心：tailscale-rs（BSD 协议，保留版权声明），以固定 commit 检出并叠加 `rust-core/patches/` 补丁，不 fork
- 不用 Go，不 fork MeshArc

## 目录

```
AppScope/     应用级配置与图标
entry/        ArkTS 入口模块（UI + VPN Extension + NAPI 层）
rust-core/    Rust 核心（tailscale-rs C ABI 封装；patches/ 为上游补丁）
scripts/      构建脚本（拉取固定 rev 上游、应用补丁、构建 arm64 静态库）
tests/        客户端离线回归与系统能力替身
docs/         立项任务卡与设计文档
website/      官网静态站点（Vue 3 + Vite）
```

## 构建（macOS + DevEco Studio）

前置：DevEco Studio（含 OpenHarmony SDK/NDK、hvigor）、Rust 工具链（`rustup toolchain install 1.98.1` + `rustup target add aarch64-unknown-linux-ohos --toolchain 1.98.1`）。

1. 构建 Rust 内核（首次会克隆上游到 `.upstream/tailscale-rs`，重置到固定 rev 并应用补丁，生成被 git 忽略的 `libymesh_core.a` / `libymeshcore.so`）：

   ```bash
   ./scripts/build-rust.sh
   ```

2. 构建 HAP。使用 `development + debug` 真机调试，`default + release` 正式打包；产品需绑定各自正确类型的本机签名。未配置签名时生成未签名包，签名材料不入库。

   ```bash
   export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
   NODE=/Applications/DevEco-Studio.app/Contents/tools/node/bin/node
   HV=/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/bin/hvigor.js
   "$NODE" "$HV" --mode module -p product=development -p module=entry@default -p buildMode=debug assembleHap --no-daemon
   ```

   Release 构建（`product=default + buildMode=release`）开启 ArkTS 混淆。应用市场检测包 v0.1.0（1000001）使用 1024×1024 分层桌面图标，软件包合法性和云测已通过，正式上架仍待资质工单结论。v0.1.1（1000002）修复首登 VPN 授权与连接状态，增加机器密钥持久化及设备管理交互，设备改名、删除和四点菜单已获真机验收确认，可上传新包进行市场检测。重装后是否复用服务端节点 ID/IP 仍需独立验收，正式上架待资质工单结论。构建后运行 `node scripts/check-release-contracts.mjs`，用本次生成的名称映射核对 NAPI、Rust 状态、设备缓存和外部 API。跨语言接口及持久化字段有增减时同步更新 `entry/obfuscation-rules.txt`。

3. 在项目根目录运行宿主机回归。先按第 1 步准备上游和补丁。Node 套件使用本地 TypeScript，可用 `YMESH_TS_JS` 指定 DevEco Studio 自带的 `typescript.js`。

   ```bash
   cargo +1.98.1 test --manifest-path rust-core/Cargo.toml --locked --no-fail-fast
   node tests/regression/run.mjs
   node docs/review-probes.mjs
   ```

   测试使用合成身份和本地系统能力替身。真机联网、系统授权、后台回收和跨进程文件锁另见[客户端修复验证记录](docs/客户端修复验证记录.md)。

### 上游补丁维护

`scripts/build-rust.sh` 会重置上游工作树到固定提交，再按文件名顺序严格应用补丁。先保存自己的上游改动。当前 `0001` 提供客户端所需接口，`0002` 适配鸿蒙网络监测，`0003` 让主动刷新返回同一响应中的本机、用户资料和对端列表。`0004` 提供本次注册的首份实时响应，供首次确认消费一次。超时、过期或字段不完整时仍主动查询。磁盘缓存不能确认连接。

`0003`、`0004` 与 `0001` 修改了相同文件。维护补丁时，在独立上游副本中应用目标补丁之前的所有补丁并暂存，再应用目标补丁、编辑并用 `git diff` 导出该层增量。将所有补丁从固定提交重放一次，确认没有重复应用。

## 许可证

BSD 3-Clause，与上游 tailscale-rs 同协议，见 [LICENSE](LICENSE)。
