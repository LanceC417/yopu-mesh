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
- **设备管理**：Tailscale API OAuth Client（devices:core）删除离线设备，Secret 存入系统资产库（不可用时降级到应用私有 preferences，并在代码中注明取舍）。
- **身份备份/恢复**：备份文件含节点私钥，界面有明确风险提示与二次确认；恢复前停稳内核、校验备份内容并清理旧状态与 netmap 缓存。
- **退出登录**：等待扩展内核停稳后删除节点密钥、身份备份、状态/设备缓存与调试日志。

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
docs/         立项任务卡与设计文档
website/      官网静态站点（Vue 3 + Vite）
```

## 构建（macOS + DevEco Studio）

前置：DevEco Studio（含 OpenHarmony SDK/NDK、hvigor）、Rust 工具链（`rustup toolchain install 1.98.1` + `rustup target add aarch64-unknown-linux-ohos --toolchain 1.98.1`）。

1. 构建 Rust 内核（首次会克隆上游到 `.upstream/tailscale-rs`，重置到固定 rev 并应用补丁，生成被 git 忽略的 `libymesh_core.a` / `libymeshcore.so`）：

   ```bash
   ./scripts/build-rust.sh
   ```

2. 构建 HAP（需要本地签名配置；签名材料不入库）：

   ```bash
   export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
   NODE=/Applications/DevEco-Studio.app/Contents/tools/node/bin/node
   HV=/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/bin/hvigor.js
   "$NODE" "$HV" --mode module -p product=default -p module=entry@default -p buildMode=debug assembleHap --no-daemon
   ```

   release 构建（`buildMode=release`）开启 ArkTS 混淆配置 `entry/build-profile.json5`。

3. 运行 Rust 单元测试（纯函数，可在宿主机执行）：

   ```bash
   cd rust-core && cargo +1.98.1 test
   ```

### 上游补丁维护

修改上游行为时：先在 `.upstream/tailscale-rs` 编辑并验证，然后重新生成补丁（注意 `0002` 只含 netmon.rs）：

```bash
cd .upstream/tailscale-rs
git diff -- src/lib.rs src/config/mod.rs crates/ts_runtime crates/control_plane/ts_control/src crates/net/underlay/ts_derp/src crates/net/protocol/ts_tunnel/src crates/net/underlay/ts_netmon ':(exclude)crates/net/underlay/ts_netmon/src/netmon.rs' > ../../rust-core/patches/0001-upstream-peers-and-profile.patch
git diff -- crates/net/underlay/ts_netmon/src/netmon.rs > ../../rust-core/patches/0002-ohos-disable-rtnetlink-netmon.patch
```

构建脚本每次都会把 `.upstream` 重置到固定 rev 并严格应用补丁，确保产物与补丁文件一致。

## 许可证

BSD 3-Clause，与上游 tailscale-rs 同协议，见 [LICENSE](LICENSE)。
