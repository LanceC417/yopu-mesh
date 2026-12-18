//! YMesh Rust core.
//!
//! 阶段 1（可行性止损门）目标：
//! 1. tailscale-rs 能在鸿蒙目标上编译运行、登录、建连、收发数据（socket 层）。
//! 2. HarmonyOS VPN Extension 的 TUN fd 与 rs 用户态 socket 层桥接（TUN 桥接）。
//!
//! 两级都通过才进入 MVP。详见 docs/立项任务卡.md。

/// 占位导出，验证工具链与 NAPI 桥接通路。
#[no_mangle]
pub extern "C" fn ymesh_core_version() -> *const std::ffi::c_char {
    c"0.1.0".as_ptr()
}
