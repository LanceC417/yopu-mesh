# YOPU组网 / YMesh

把你的设备组成只有你能访问的私人网络。

YMesh 是基于官方 [tailscale-rs](https://github.com/tailscale/tailscale-rs) 的 HarmonyOS 原生客户端，聚焦 rs 引擎在鸿蒙端的落地：桥接层、NAPI、ArkUI 原生体验与系统能力接入。不重造官方正在实现的核心引擎。

> 兼容 Tailscale 网络的第三方鸿蒙客户端，非官方出品。Tailscale 是 Tailscale Inc. 的商标。
>
> 实验性质：tailscale-rs 官方定位为 work-in-progress library，加密未经审计，请勿用于生产环境。

## 状态

立项阶段。第一阶段为可行性验证（止损门），分两级：

1. **socket 层**：tailscale-rs 能否在鸿蒙上编译运行、登录、建连、收发数据。
2. **TUN 桥接**：HarmonyOS VPN Extension 的 TUN fd 与 rs 用户态 socket 层能否桥接，实现全局流量走私人网络。

两级都通过才进入 MVP。完整立项背景、技术路线、竞品与风险见 [docs/立项任务卡.md](docs/立项任务卡.md)。

## 技术路线

- ArkTS UI + HarmonyOS VPN Extension
- Rust 核心：tailscale-rs（BSD 协议，保留版权声明）
- 不用 Go，不 fork MeshArc

## 目录

```
AppScope/     应用级配置
entry/        ArkTS 入口模块（UI + VPN Extension）
rust-core/    Rust 核心（tailscale-rs 封装，待接入）
assets/       图标等品牌资产
docs/         立项任务卡与设计文档
website/      官网与可交互界面预览（Vue 3 + Vite）
```

## 许可证

BSD 3-Clause，与上游 tailscale-rs 同协议，见 [LICENSE](LICENSE)。
