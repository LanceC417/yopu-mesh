//! YMesh Rust core：基于官方 tailscale-rs 的薄封装，经 C ABI 暴露给鸿蒙 NAPI 层。
//!
//! 阶段 1a：真实内核启动、真实登录链路（浏览器授权 URL / auth key）、tailnet 地址与 peer 列表。
//! 阶段 1b：TUN fd 桥接在此之后接入。

use std::ffi::{CStr, CString, c_char};
use std::net::Ipv4Addr;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tailscale::{AuthState, Config, Device, Error as TsError};

const KEY_FILE_NAME: &str = "tailscale_keys.json";
const CONFIG_TIMEOUT: Duration = Duration::from_secs(10);
const DEVICE_TIMEOUT: Duration = Duration::from_secs(30);
const AUTH_WAIT_TIMEOUT: Duration = Duration::from_secs(30);
const QUERY_TIMEOUT: Duration = Duration::from_secs(8);
const REFRESH_INTERVAL: Duration = Duration::from_secs(5);

#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
struct NodeSummary {
    id: String,
    hostname: String,
    dns_name: String,
    ipv4: String,
    ipv6: String,
    online: bool,
    last_seen: String,
    key_expiry: String,
    tailnet: String,
    latency_ms: i64,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct CoreStatus {
    phase: String,
    auth_url: String,
    error: String,
    ipv4: String,
    hostname: String,
    tailnet: String,
    login_name: String,
    display_name: String,
    avatar_url: String,
    self_node: Option<NodeSummary>,
    peers: Vec<NodeSummary>,
}

impl Default for CoreStatus {
    fn default() -> Self {
        Self {
            phase: "idle".to_string(),
            auth_url: String::new(),
            error: String::new(),
            ipv4: String::new(),
            hostname: String::new(),
            tailnet: String::new(),
            login_name: String::new(),
            display_name: String::new(),
            avatar_url: String::new(),
            self_node: None,
            peers: Vec::new(),
        }
    }
}

struct CoreState {
    runtime: tokio::runtime::Runtime,
    generation: AtomicU64,
    shared: Mutex<CoreStatus>,
    device: Mutex<Option<Device>>,
    data_dir: Mutex<String>,
    /// 预热模式下的 raw-overlay 上行入口（连接时交给 TUN 泵继续使用）。
    warm_in_tx: Mutex<Option<tokio::sync::mpsc::UnboundedSender<Vec<u8>>>>,
    /// 预热模式下的 raw-overlay 下行出口（连接时交给 TUN 泵）。
    warm_out_rx: Mutex<Option<tokio::sync::mpsc::UnboundedReceiver<Vec<u8>>>>,
    /// 连接请求带来的 TUN fd，等待预热运行时挂载。
    pending_tun_fd: Mutex<Option<i32>>,
    /// 唤醒预热循环去挂载 TUN。
    attach_notify: tokio::sync::Notify,
    /// 当前 TUN 泵（上行读取线程）的停止标记。
    pump_stop: Mutex<Option<Arc<AtomicBool>>>,
    /// 下行包写入的目标 TUN fd；-1 表示当前未挂载 TUN（预热态）。
    active_tun_fd: Arc<AtomicI32>,
    /// 是否已挂载 TUN。
    attached: AtomicBool,
    /// 扩展请求卸载 TUN 的标记。
    detach_requested: AtomicBool,
}

fn core_state() -> &'static CoreState {
    static CORE: OnceLock<CoreState> = OnceLock::new();
    CORE.get_or_init(|| CoreState {
        runtime: tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("ymesh-core")
            .build()
            .expect("failed to start tokio runtime"),
        generation: AtomicU64::new(0),
        shared: Mutex::new(CoreStatus::default()),
        device: Mutex::new(None),
        data_dir: Mutex::new(String::new()),
        warm_in_tx: Mutex::new(None),
        warm_out_rx: Mutex::new(None),
        pending_tun_fd: Mutex::new(None),
        attach_notify: tokio::sync::Notify::new(),
        pump_stop: Mutex::new(None),
        active_tun_fd: Arc::new(AtomicI32::new(-1)),
        attached: AtomicBool::new(false),
        detach_requested: AtomicBool::new(false),
    })
}

fn stop_current_pump(state: &'static CoreState) {
    if let Some(flag) = state.pump_stop.lock().unwrap_or_else(|p| p.into_inner()).take() {
        flag.store(true, Ordering::SeqCst);
    }
}

fn clear_warm_channels(state: &'static CoreState) {
    *state.warm_in_tx.lock().unwrap_or_else(|p| p.into_inner()) = None;
    *state.warm_out_rx.lock().unwrap_or_else(|p| p.into_inner()) = None;
    *state.pending_tun_fd.lock().unwrap_or_else(|p| p.into_inner()) = None;
}

fn lock_shared() -> MutexGuard<'static, CoreStatus> {
    core_state().shared.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn lock_device() -> MutexGuard<'static, Option<Device>> {
    core_state().device.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn ensure_trace(_data_dir: &str) {}

/// 诊断日志在发布路径默认关闭；仅本地调试时改为 true。
const DEBUG_LOG: bool = false;

fn debug_log(data_dir: &str, message: &str) {
    if !DEBUG_LOG {
        return;
    }
    use std::io::Write;
    let path = format!("{}/core_debug.log", data_dir.trim_end_matches('/'));
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(file, "{}", message);
    }
}

fn cleanup_old_logs(data_dir: &str) {
    let base = data_dir.trim_end_matches('/');
    let _ = std::fs::remove_file(format!("{base}/core_debug.log"));
    let _ = std::fs::remove_file(format!("{base}/core_trace.log"));
}

fn status_file_path(data_dir: &str) -> String {
    format!("{}/vpn_status.json", data_dir.trim_end_matches('/'))
}

fn status_cache_path(data_dir: &str) -> String {
    format!("{}/status_cache.json", data_dir.trim_end_matches('/'))
}

fn write_json_atomic(path: &str, json: &str) {
    let tmp = format!("{path}.tmp");
    if std::fs::write(&tmp, json).is_ok() {
        let _ = std::fs::rename(&tmp, path);
    }
}

fn write_status_file(data_dir: &str, status: &CoreStatus) {
    if data_dir.is_empty() {
        return;
    }
    let json = serde_json::to_string(status)
        .unwrap_or_else(|_| "{\"phase\":\"error\",\"error\":\"serialize\"}".to_string());
    write_json_atomic(&status_file_path(data_dir), &json);
}

fn publish_status() {
    let state = core_state();
    let data_dir = state.data_dir.lock().unwrap_or_else(|p| p.into_inner()).clone();
    if data_dir.is_empty() {
        return;
    }
    let status = lock_shared().clone();
    write_status_file(&data_dir, &status);
    // 缓存最近一次真实授权状态：下次建立 VPN 隧道时可立即呈现已连接与上次的节点列表，
    // 随后由控制面真实刷新覆盖。
    if status.phase == "authorized" && !status.ipv4.is_empty() {
        if let Ok(json) = serde_json::to_string(&status) {
            write_json_atomic(&status_cache_path(&data_dir), &json);
        }
    }
}

fn read_cached_status(data_dir: &str) -> Option<CoreStatus> {
    let text = std::fs::read_to_string(status_cache_path(data_dir)).ok()?;
    let cached = serde_json::from_str::<CoreStatus>(&text).ok()?;
    if cached.ipv4.is_empty() {
        return None;
    }
    Some(cached)
}

fn preload_cached_status(data_dir: &str) {
    let Some(mut cached) = read_cached_status(data_dir) else {
        return;
    };
    cached.phase = "authorized".to_string();
    cached.auth_url.clear();
    cached.error.clear();
    *lock_shared() = cached;
    publish_status();
}

/// 预热阶段用来触发路径探测与隧道握手的极小 UDP 探测包（发往对端 UDP:9，对端通常直接丢弃）。
fn build_warm_probe(src: Ipv4Addr, dst: Ipv4Addr) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(28);
    pkt.push(0x45);
    pkt.push(0x00);
    pkt.extend_from_slice(&28u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.push(64);
    pkt.push(17);
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&src.octets());
    pkt.extend_from_slice(&dst.octets());
    let mut sum = 0u32;
    let mut i = 0usize;
    while i + 1 < 20 {
        sum += u16::from_be_bytes([pkt[i], pkt[i + 1]]) as u32;
        i += 2;
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    let csum = !(sum as u16);
    pkt[10] = (csum >> 8) as u8;
    pkt[11] = (csum & 0xff) as u8;
    pkt.extend_from_slice(&40000u16.to_be_bytes());
    pkt.extend_from_slice(&9u16.to_be_bytes());
    pkt.extend_from_slice(&8u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt
}

fn packet_brief(pkt: &[u8]) -> String {
    if pkt.len() >= 20 && (pkt[0] >> 4) == 4 {
        let proto = pkt[9];
        let src = format!("{}.{}.{}.{}", pkt[12], pkt[13], pkt[14], pkt[15]);
        let dst = format!("{}.{}.{}.{}", pkt[16], pkt[17], pkt[18], pkt[19]);
        let ihl = ((pkt[0] & 0x0f) as usize) * 4;
        let mut extra = String::new();
        if proto == 6 && pkt.len() >= ihl + 14 {
            let sport = u16::from_be_bytes([pkt[ihl], pkt[ihl + 1]]);
            let dport = u16::from_be_bytes([pkt[ihl + 2], pkt[ihl + 3]]);
            let flags = pkt[ihl + 13];
            extra = format!(" sport={sport} dport={dport} flags=0x{flags:02x}");
        }
        format!("v4 proto={proto} {src}->{dst} len={}{extra}", pkt.len())
    } else {
        format!("len={}", pkt.len())
    }
}

fn checksum_status(pkt: &[u8]) -> &'static str {
    if pkt.len() < 20 || (pkt[0] >> 4) != 4 {
        return "not-v4";
    }
    let ihl = ((pkt[0] & 0x0f) as usize) * 4;
    if ihl < 20 || pkt.len() < ihl {
        return "bad-ihl";
    }
    // IPv4 header checksum must sum to 0xffff
    let mut sum = 0u32;
    let mut i = 0usize;
    while i + 1 < ihl {
        sum += u16::from_be_bytes([pkt[i], pkt[i + 1]]) as u32;
        i += 2;
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    if (sum & 0xffff) != 0xffff {
        return "bad-ip-csum";
    }
    if pkt[9] != 6 {
        return "ip-ok";
    }
    let tcp_len = pkt.len() - ihl;
    let mut tsum = 0u32;
    // pseudo header
    tsum += u16::from_be_bytes([pkt[12], pkt[13]]) as u32;
    tsum += u16::from_be_bytes([pkt[14], pkt[15]]) as u32;
    tsum += u16::from_be_bytes([pkt[16], pkt[17]]) as u32;
    tsum += u16::from_be_bytes([pkt[18], pkt[19]]) as u32;
    tsum += 6u32;
    tsum += tcp_len as u32;
    let mut j = ihl;
    while j + 1 < pkt.len() {
        tsum += u16::from_be_bytes([pkt[j], pkt[j + 1]]) as u32;
        j += 2;
    }
    if j < pkt.len() {
        tsum += (pkt[j] as u32) << 8;
    }
    while tsum >> 16 != 0 {
        tsum = (tsum & 0xffff) + (tsum >> 16);
    }
    if (tsum & 0xffff) != 0xffff {
        return "bad-tcp-csum";
    }
    "ok"
}

fn spawn_tun_pump(
    fd: i32,
    packets_in: tokio::sync::mpsc::UnboundedSender<Vec<u8>>,
    mut packets_out: tokio::sync::mpsc::UnboundedReceiver<Vec<u8>>,
    log_dir: String,
    stop: Arc<AtomicBool>,
) {
    let log_dir_r = log_dir.clone();
    let stop_r = stop.clone();
    std::thread::spawn(move || {
        let mut buf = vec![0u8; 65536];
        let mut count = 0u64;
        loop {
            if stop_r.load(Ordering::SeqCst) {
                break;
            }
            let mut pfd = libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut pfd, 1, 500) };
            if ready < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                debug_log(&log_dir_r, &format!("tun poll error: {err}"));
                break;
            }
            if ready == 0 {
                if stop_r.load(Ordering::SeqCst) {
                    break;
                }
                continue;
            }
            if (pfd.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL)) != 0 &&
                (pfd.revents & libc::POLLIN) == 0 {
                debug_log(&log_dir_r, "tun poll hangup");
                break;
            }
            let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
            if n > 0 {
                count += 1;
                let pkt = buf[..n as usize].to_vec();
                if count <= 60 {
                    debug_log(&log_dir_r, &format!("tun read #{count}: {}", packet_brief(&pkt)));
                } else if count == 61 {
                    debug_log(&log_dir_r, "tun read more packets...");
                }
                if packets_in.send(pkt).is_err() {
                    break;
                }
            } else if n < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::WouldBlock ||
                    err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                debug_log(&log_dir_r, &format!("tun read error: {err}"));
                break;
            } else {
                break;
            }
        }
    });
    std::thread::spawn(move || {
        let mut count = 0u64;
        loop {
            if stop.load(Ordering::SeqCst) {
                break;
            }
            let Some(pkt) = packets_out.blocking_recv() else {
                break;
            };
            count += 1;
            if count <= 60 {
                debug_log(&log_dir, &format!("tun write #{count}: {} csum={}", packet_brief(&pkt), checksum_status(&pkt)));
            } else if count == 61 {
                debug_log(&log_dir, "tun write more packets...");
            }
            let mut written = 0usize;
            while written < pkt.len() {
                let n = unsafe {
                    libc::write(
                        fd,
                        pkt[written..].as_ptr() as *const libc::c_void,
                        pkt.len() - written,
                    )
                };
                if n > 0 {
                    if written == 0 && count <= 3 {
                        debug_log(&log_dir, &format!("tun write #{count} returned {n} bytes"));
                    }
                    written += n as usize;
                } else if n < 0 {
                    let err = std::io::Error::last_os_error();
                    if written == 0 && count <= 3 {
                        debug_log(&log_dir, &format!("tun write #{count} attempt err: {err}"));
                    }
                    if err.kind() == std::io::ErrorKind::WouldBlock ||
                        err.kind() == std::io::ErrorKind::Interrupted {
                        let mut pfd = libc::pollfd {
                            fd,
                            events: libc::POLLOUT,
                            revents: 0,
                        };
                        unsafe { libc::poll(&mut pfd, 1, 300); }
                        continue;
                    }
                    debug_log(&log_dir, &format!("tun write error after {written}/{} bytes: {err}", pkt.len()));
                    return;
                } else {
                    return;
                }
            }
        }
        debug_log(&log_dir, "tun write channel closed");
    });
}

/// 预热运行时的上行读取线程：从当前 TUN fd 读包送入 overlay（可随 attach/detach 重新创建）。
fn spawn_tun_uplink(
    fd: i32,
    packets_in: tokio::sync::mpsc::UnboundedSender<Vec<u8>>,
    stop: Arc<AtomicBool>,
    log_dir: String,
) {
    std::thread::spawn(move || {
        let mut buf = vec![0u8; 65536];
        loop {
            if stop.load(Ordering::SeqCst) {
                break;
            }
            let mut pfd = libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut pfd, 1, 200) };
            if ready < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                debug_log(&log_dir, &format!("tun uplink poll error: {err}"));
                break;
            }
            if ready == 0 {
                continue;
            }
            if (pfd.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL)) != 0 &&
                (pfd.revents & libc::POLLIN) == 0 {
                break;
            }
            let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
            if n > 0 {
                if packets_in.send(buf[..n as usize].to_vec()).is_err() {
                    break;
                }
            } else if n < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::WouldBlock ||
                    err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                debug_log(&log_dir, &format!("tun uplink read error: {err}"));
                break;
            } else {
                break;
            }
        }
    });
}

/// 预热运行时的下行写线程：常驻读取 overlay 下行包，写入当前挂载的 TUN fd（未挂载时丢弃）。
fn spawn_tun_downlink(
    mut packets_out: tokio::sync::mpsc::UnboundedReceiver<Vec<u8>>,
    active_fd: Arc<AtomicI32>,
    log_dir: String,
) {
    std::thread::spawn(move || {
        while let Some(pkt) = packets_out.blocking_recv() {
            let fd = active_fd.load(Ordering::SeqCst);
            if fd < 0 {
                continue;
            }
            let mut written = 0usize;
            while written < pkt.len() {
                let n = unsafe {
                    libc::write(
                        fd,
                        pkt[written..].as_ptr() as *const libc::c_void,
                        pkt.len() - written,
                    )
                };
                if n > 0 {
                    written += n as usize;
                } else if n < 0 {
                    let err = std::io::Error::last_os_error();
                    if err.kind() == std::io::ErrorKind::WouldBlock ||
                        err.kind() == std::io::ErrorKind::Interrupted {
                        if active_fd.load(Ordering::SeqCst) != fd {
                            break;
                        }
                        let mut pfd = libc::pollfd {
                            fd,
                            events: libc::POLLOUT,
                            revents: 0,
                        };
                        unsafe { libc::poll(&mut pfd, 1, 100); }
                        if active_fd.load(Ordering::SeqCst) != fd {
                            break;
                        }
                        continue;
                    }
                    debug_log(&log_dir, &format!("tun downlink write error: {err}"));
                    break;
                } else {
                    break;
                }
            }
        }
        debug_log(&log_dir, "tun downlink channel closed");
    });
}

fn node_to_summary(node: &tailscale::NodeInfo, latency_ms: i64) -> NodeSummary {
    let status_text = node.status.to_string();
    let online = status_text.starts_with("online");
    // 上游 NodeStatus 的离线时间为展示字符串而非结构化时间，界面先用 “—” 占位。
    let last_seen = String::new();
    let key_expiry = node
        .node_key_expiry
        .as_ref()
        .map(|ts| ts.to_string().chars().take(10).collect::<String>())
        .unwrap_or_default();
    NodeSummary {
        id: node.stable_id.0.clone(),
        hostname: node.hostname.clone(),
        dns_name: node.fqdn_opt(false).unwrap_or_default(),
        ipv4: node.tailnet_address.ipv4.addr().to_string(),
        ipv6: node.tailnet_address.ipv6.addr().to_string(),
        online,
        last_seen,
        key_expiry,
        tailnet: node.tailnet.clone().unwrap_or_default(),
        latency_ms,
    }
}

fn error_code(err: &TsError) -> &'static str {
    match err {
        TsError::AuthKeyRejected => "authkey_rejected",
        TsError::KeyFileRead => "keyfile_read",
        TsError::KeyFileWrite => "keyfile_write",
        TsError::Timeout => "timeout",
        TsError::ConnectionReset => "connection_reset",
        TsError::DeviceShutdown => "shutdown",
        _ => "internal",
    }
}

fn error_text(err: &TsError) -> String {
    format!("{}|{}", error_code(err), err)
}

fn set_phase_error(run_id: u64, code: &str) {
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    {
        let mut shared = lock_shared();
        shared.phase = "error".to_string();
        shared.error = code.to_string();
        shared.auth_url.clear();
    }
    publish_status();
}

fn set_authorizing(run_id: u64, url: &str) {
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    {
        let mut shared = lock_shared();
        shared.phase = "authorizing".to_string();
        shared.auth_url = url.to_string();
        shared.error.clear();
    }
    publish_status();
}

async fn refresh_once(device: &Device, run_id: u64) {
    let ipv4 = match tokio::time::timeout(QUERY_TIMEOUT, device.ipv4_addr()).await {
        Ok(Ok(addr)) => addr.to_string(),
        _ => return,
    };
    let self_node = match tokio::time::timeout(QUERY_TIMEOUT, device.self_node()).await {
        Ok(Ok(node)) => Some(node_to_summary(&node, -1)),
        _ => None,
    };
    let profile = match tokio::time::timeout(QUERY_TIMEOUT, device.self_profile()).await {
        Ok(Ok(profile)) => profile,
        _ => None,
    };
    let raw_peers = match tokio::time::timeout(QUERY_TIMEOUT, device.peers_with_latency()).await {
        Ok(Ok(list)) => list,
        _ => Vec::new(),
    };
    let peers = raw_peers
        .iter()
        .map(|(node, latency)| {
            let ms = latency.map(|d| d.as_millis().min(i64::MAX as u128) as i64).unwrap_or(-1);
            node_to_summary(node, ms)
        })
        .collect::<Vec<_>>();
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    let mut shared = lock_shared();
    shared.phase = "authorized".to_string();
    shared.auth_url.clear();
    shared.error.clear();
    shared.ipv4 = ipv4;
    if let Some(node) = &self_node {
        shared.hostname = node.hostname.clone();
        shared.tailnet = node.tailnet.clone();
    }
    if let Some(profile) = &profile {
        shared.login_name = profile.login_name.clone();
        shared.display_name = profile.display_name.clone().unwrap_or_default();
        shared.avatar_url = profile.profile_pic_url.clone().unwrap_or_default();
    }
    shared.self_node = self_node;
    shared.peers = peers;
    drop(shared);
    publish_status();
}

async fn run_login(
    run_id: u64,
    data_dir: String,
    auth_key: Option<String>,
    hostname: Option<String>,
    tun_fd: Option<i32>,
) {
    let state = core_state();
    // 等待上一代设备释放密钥文件。
    if run_id > 1 {
        tokio::time::sleep(Duration::from_millis(350)).await;
    }
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }

    ensure_trace(&data_dir);
    cleanup_old_logs(&data_dir);
    let keys_path = format!("{}/{}", data_dir.trim_end_matches('/'), KEY_FILE_NAME);
    debug_log(&data_dir, &format!("run {run_id}: loading keys {keys_path}"));
    let config = match tokio::time::timeout(CONFIG_TIMEOUT, Config::default_with_key_file(&keys_path)).await {
        Ok(Ok(config)) => config,
        Ok(Err(err)) => {
            debug_log(&data_dir, &format!("run {run_id}: keys error {err:?}"));
            set_phase_error(run_id, &error_text(&err));
            return;
        }
        Err(_) => {
            debug_log(&data_dir, &format!("run {run_id}: keys timeout"));
            set_phase_error(run_id, "keys_timeout|key file timeout");
            return;
        }
    };
    let mut config = config;
    config.client_name = Some("ymesh".to_string());
    config.netmap_cache_path = Some(format!("{}/netmap_cache.json", data_dir.trim_end_matches('/')));
    config.requested_hostname = Some(match hostname {
        Some(name) if !name.trim().is_empty() => name.trim().to_string(),
        _ => "ymesh".to_string(),
    });
    if let Some(fd) = tun_fd {
        let (in_tx, in_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
        let (out_tx, out_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
        stop_current_pump(state);
        let stop = Arc::new(AtomicBool::new(false));
        *state.pump_stop.lock().unwrap_or_else(|p| p.into_inner()) = Some(stop.clone());
        spawn_tun_pump(fd, in_tx, out_rx, data_dir.clone(), stop);
        config.tun_bridge = Some(tailscale::TunBridge {
            packets_in: std::sync::Arc::new(tokio::sync::Mutex::new(in_rx)),
            packets_out: out_tx,
        });
    }

    debug_log(&data_dir, &format!("run {run_id}: device new begin host={:?}", config.requested_hostname));
    let device = match tokio::time::timeout(DEVICE_TIMEOUT, Device::new(&config, auth_key)).await {
        Ok(Ok(device)) => {
            debug_log(&data_dir, &format!("run {run_id}: device new ok"));
            device
        }
        Ok(Err(err)) => {
            debug_log(&data_dir, &format!("run {run_id}: device new error {err:?}"));
            set_phase_error(run_id, &error_text(&err));
            return;
        }
        Err(_) => {
            debug_log(&data_dir, &format!("run {run_id}: device new timeout"));
            set_phase_error(run_id, "network|device startup timeout");
            return;
        }
    };
    if state.generation.load(Ordering::SeqCst) != run_id {
        let _ = tokio::time::timeout(Duration::from_secs(2), device.shutdown(Some(Duration::from_secs(1)))).await;
        return;
    }
    *lock_device() = Some(device.clone());
    wait_authorized_and_refresh(&device, run_id, &data_dir).await;
}

/// 等待控制面授权完成并持续刷新状态（登录核心与预热挂载 TUN 后共用）。
async fn wait_authorized_and_refresh(device: &Device, run_id: u64, data_dir: &str) {
    let state = core_state();
    let mut last_url = String::new();
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        match tokio::time::timeout(AUTH_WAIT_TIMEOUT, device.is_authorized()).await {
            Ok(Ok(AuthState::Authorized)) => {
                debug_log(data_dir, &format!("run {run_id}: authorized"));
                break;
            }
            Ok(Ok(AuthState::NotAuthorized(url))) => {
                let url_text = url.to_string();
                debug_log(data_dir, &format!("run {run_id}: auth url {url_text}"));
                if url_text != last_url {
                    last_url = url_text.clone();
                    set_authorizing(run_id, &url_text);
                }
            }
            Ok(Err(err)) => {
                if state.generation.load(Ordering::SeqCst) != run_id {
                    return;
                }
                debug_log(data_dir, &format!("run {run_id}: auth error {err:?}"));
                set_phase_error(run_id, &error_text(&err));
                return;
            }
            Err(_) => {
                // 控制面尚未响应：保持当前阶段继续等待。
            }
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }

    refresh_once(device, run_id).await;
    let mut iteration: u32 = 0;
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        tokio::time::sleep(REFRESH_INTERVAL).await;
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        refresh_once(device, run_id).await;
        // 每 15 秒主动向控制面拉一次最新 netmap，及时同步网页端的改名等变更（不阻塞状态刷新）。
        iteration = iteration.wrapping_add(1);
        if iteration % 3 == 0 {
            let _ = tokio::time::timeout(QUERY_TIMEOUT, device.refresh_netmap()).await;
        }
    }
}

/// 半预热：启动内核（无 TUN、不注册控制面），提前完成控制面传输连接、缓存 netmap 重放、
/// DERP 连接与对端路径/握手探测；收到 TUN fd 后再挂载数据面并开始注册。
async fn run_warm(run_id: u64, data_dir: String, hostname: Option<String>) {
    let state = core_state();
    if run_id > 1 {
        tokio::time::sleep(Duration::from_millis(350)).await;
    }
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }

    cleanup_old_logs(&data_dir);
    let keys_path = format!("{}/{}", data_dir.trim_end_matches('/'), KEY_FILE_NAME);
    let config = match tokio::time::timeout(CONFIG_TIMEOUT, Config::default_with_key_file(&keys_path)).await {
        Ok(Ok(config)) => config,
        Ok(Err(err)) => {
            set_phase_error(run_id, &error_text(&err));
            return;
        }
        Err(_) => {
            set_phase_error(run_id, "keys_timeout|key file timeout");
            return;
        }
    };
    let mut config = config;
    config.client_name = Some("ymesh".to_string());
    config.netmap_cache_path = Some(format!("{}/netmap_cache.json", data_dir.trim_end_matches('/')));
    config.defer_registration = false;
    config.requested_hostname = Some(match hostname {
        Some(name) if !name.trim().is_empty() => name.trim().to_string(),
        _ => "ymesh".to_string(),
    });

    let (in_tx, in_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    let (out_tx, out_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    *state.warm_in_tx.lock().unwrap_or_else(|p| p.into_inner()) = Some(in_tx.clone());
    *state.warm_out_rx.lock().unwrap_or_else(|p| p.into_inner()) = None;
    state.active_tun_fd.store(-1, Ordering::SeqCst);
    state.attached.store(false, Ordering::SeqCst);
    state.detach_requested.store(false, Ordering::SeqCst);
    *state.pending_tun_fd.lock().unwrap_or_else(|p| p.into_inner()) = None;
    spawn_tun_downlink(out_rx, state.active_tun_fd.clone(), data_dir.clone());
    config.tun_bridge = Some(tailscale::TunBridge {
        packets_in: Arc::new(tokio::sync::Mutex::new(in_rx)),
        packets_out: out_tx,
    });

    debug_log(&data_dir, &format!("warm {run_id}: device new begin"));
    let device = match tokio::time::timeout(DEVICE_TIMEOUT, Device::new(&config, None)).await {
        Ok(Ok(device)) => device,
        Ok(Err(err)) => {
            set_phase_error(run_id, &error_text(&err));
            return;
        }
        Err(_) => {
            set_phase_error(run_id, "network|warm startup timeout");
            return;
        }
    };
    if state.generation.load(Ordering::SeqCst) != run_id {
        let _ = tokio::time::timeout(Duration::from_secs(2), device.shutdown(Some(Duration::from_secs(1)))).await;
        return;
    }
    *lock_device() = Some(device.clone());
    debug_log(&data_dir, &format!("warm {run_id}: device ready"));

    {
        let mut shared = lock_shared();
        shared.phase = "warm".to_string();
        shared.error.clear();
    }
    publish_status();

    let cached = read_cached_status(&data_dir);
    let src = cached
        .as_ref()
        .and_then(|s| s.ipv4.parse::<Ipv4Addr>().ok());
    let targets: Vec<Ipv4Addr> = cached
        .as_ref()
        .map(|s| {
            s.peers
                .iter()
                .filter(|peer| peer.online)
                .filter_map(|peer| peer.ipv4.parse::<Ipv4Addr>().ok())
                .collect()
        })
        .unwrap_or_default();

    // 预热运行时主循环：控制面保持连接（全预热，对端可见）；TUN 可按需挂载/卸载，
    // 卸载后内核、DERP 连接、路径与隧道会话全部保留，再次挂载即可直接收发。
    let mut authorized = false;
    let mut last_url = String::new();
    let mut attach_started: Option<Instant> = None;
    let mut last_probe: Option<Instant> = None;
    let mut last_refresh: Option<Instant> = None;
    let mut last_netmap: Option<Instant> = None;
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            stop_current_pump(state);
            state.active_tun_fd.store(-1, Ordering::SeqCst);
            return;
        }

        // 挂载 TUN
        let pending = state.pending_tun_fd.lock().unwrap_or_else(|p| p.into_inner()).take();
        if let Some(fd) = pending {
            state.detach_requested.store(false, Ordering::SeqCst);
            stop_current_pump(state);
            let stop = Arc::new(AtomicBool::new(false));
            *state.pump_stop.lock().unwrap_or_else(|p| p.into_inner()) = Some(stop.clone());
            if let Some(tx) = state.warm_in_tx.lock().unwrap_or_else(|p| p.into_inner()).clone() {
                spawn_tun_uplink(fd, tx, stop, data_dir.clone());
            }
            state.active_tun_fd.store(fd, Ordering::SeqCst);
            state.attached.store(true, Ordering::SeqCst);
            authorized = false;
            last_url.clear();
            attach_started = Some(Instant::now());
            preload_cached_status(&data_dir);
            last_refresh = None;
            // 数据面先用保留的会话/路径，控制面在后台重新上线（首次启动时已在线，为 no-op）。
            let online_device = device.clone();
            let online_dir = data_dir.clone();
            tokio::spawn(async move {
                let res = tokio::time::timeout(Duration::from_secs(8), online_device.go_online()).await;
                debug_log(&online_dir, &format!("warm: go_online result={res:?}"));
            });
            debug_log(&data_dir, &format!("warm {run_id}: attached tun fd={fd}"));
        }

        // 卸载 TUN（断开连接，保持内核预热/在线）
        if state.detach_requested.swap(false, Ordering::SeqCst) {
            stop_current_pump(state);
            state.active_tun_fd.store(-1, Ordering::SeqCst);
            if state.attached.swap(false, Ordering::SeqCst) {
                authorized = false;
                last_url.clear();
                attach_started = None;
                {
                    let mut shared = lock_shared();
                    shared.phase = "warm".to_string();
                    shared.error.clear();
                }
                publish_status();
            }
            // 关闭控制面连接，让 tailnet 判定本机离线；其余运行时状态（DERP/路径/会话）保留。
            let off_res = tokio::time::timeout(QUERY_TIMEOUT, device.go_offline()).await;
            debug_log(&data_dir, &format!("warm {run_id}: detached tun, go_offline={off_res:?}"));
        }

        let attached = state.attached.load(Ordering::SeqCst);

        if attached && !authorized {
            match tokio::time::timeout(Duration::from_millis(600), device.is_authorized()).await {
                Ok(Ok(AuthState::Authorized)) => {
                    authorized = true;
                    last_refresh = None;
                    debug_log(&data_dir, &format!("warm {run_id}: authorized (online)"));
                }
                Ok(Ok(AuthState::NotAuthorized(url))) => {
                    let url_text = url.to_string();
                    if url_text != last_url {
                        last_url = url_text.clone();
                        set_authorizing(run_id, &url_text);
                    }
                }
                Ok(Err(err)) => {
                    if state.generation.load(Ordering::SeqCst) == run_id {
                        // 重新上线时控制面 actor 正在重建，短时间内的查询失败按瞬时错误处理。
                        let settling = attach_started
                            .map(|t| t.elapsed() < Duration::from_secs(6))
                            .unwrap_or(false);
                        debug_log(&data_dir, &format!("warm {run_id}: is_authorized err settling={settling} err={err:?}"));
                        if !settling {
                            set_phase_error(run_id, &error_text(&err));
                            authorized = false;
                        }
                    }
                }
                Err(_) => {}
            }
        }

        if attached && authorized {
            let due = last_refresh.map(|t| t.elapsed() >= REFRESH_INTERVAL).unwrap_or(true);
            if due {
                refresh_once(&device, run_id).await;
                last_refresh = Some(Instant::now());
                if last_netmap.map(|t| t.elapsed() >= Duration::from_secs(15)).unwrap_or(true) {
                    let _ = tokio::time::timeout(QUERY_TIMEOUT, device.refresh_netmap()).await;
                    last_netmap = Some(Instant::now());
                }
            }
        } else if !attached {
            let due = last_probe.map(|t| t.elapsed() >= Duration::from_millis(900)).unwrap_or(true);
            if due {
                if let (Some(src), Some(tx)) =
                    (src, state.warm_in_tx.lock().unwrap_or_else(|p| p.into_inner()).clone())
                {
                    for dst in &targets {
                        let _ = tx.send(build_warm_probe(src, *dst));
                    }
                }
                last_probe = Some(Instant::now());
            }
        }

        let _ = tokio::time::timeout(Duration::from_millis(200), state.attach_notify.notified()).await;
    }
}

fn start_warm_inner(data_dir: String, hostname: Option<String>) {
    let state = core_state();
    stop_current_pump(state);
    state.active_tun_fd.store(-1, Ordering::SeqCst);
    state.attached.store(false, Ordering::SeqCst);
    state.detach_requested.store(false, Ordering::SeqCst);
    let run_id = state.generation.fetch_add(1, Ordering::SeqCst) + 1;
    let previous = lock_device().take();
    if let Some(device) = previous {
        state.runtime.spawn(async move {
            let _ = device.force_shutdown(None).await;
        });
    }
    *state.data_dir.lock().unwrap_or_else(|p| p.into_inner()) = data_dir.clone();
    clear_warm_channels(state);
    *lock_shared() = CoreStatus { phase: "warm".to_string(), ..Default::default() };
    publish_status();
    state.runtime.spawn(run_warm(run_id, data_dir, hostname));
}

fn c_string(text: &str) -> *mut c_char {
    match CString::new(text) {
        Ok(value) => value.into_raw(),
        Err(_) => CString::new("{\"phase\":\"error\",\"error\":\"nul\"}").unwrap().into_raw(),
    }
}

fn cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr).to_str().ok().map(|value| value.to_string()) }
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_core_version() -> *const c_char {
    c"0.1.0-tailscale-rs-0.8.0".as_ptr()
}

fn start_login_inner(
    data_dir: String,
    auth_key: Option<String>,
    hostname: Option<String>,
    tun_fd: Option<i32>,
) {
    let state = core_state();
    stop_current_pump(state);
    clear_warm_channels(state);
    state.active_tun_fd.store(-1, Ordering::SeqCst);
    state.attached.store(false, Ordering::SeqCst);
    state.detach_requested.store(false, Ordering::SeqCst);
    let run_id = state.generation.fetch_add(1, Ordering::SeqCst) + 1;
    let previous = lock_device().take();
    if let Some(device) = previous {
        let log_dir = state.data_dir.lock().unwrap_or_else(|p| p.into_inner()).clone();
        state.runtime.spawn(async move {
            debug_log(&log_dir, "stop: graceful shutdown begin");
            let status = device.force_shutdown(None).await;
            debug_log(&log_dir, &format!("stop: graceful shutdown done {status:?}"));
        });
    }
    *state.data_dir.lock().unwrap_or_else(|p| p.into_inner()) = data_dir.clone();
    *lock_shared() = CoreStatus { phase: "starting".to_string(), ..Default::default() };
    publish_status();
    if tun_fd.is_some() {
        preload_cached_status(&data_dir);
    }
    state.runtime.spawn(run_login(run_id, data_dir, auth_key, hostname, tun_fd));
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_login_start(data_dir: *const c_char, auth_key: *const c_char, hostname: *const c_char) {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return;
    };
    let auth_key = cstr_to_string(auth_key).filter(|key| !key.trim().is_empty());
    let hostname = cstr_to_string(hostname);
    start_login_inner(data_dir, auth_key, hostname, None);
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_login_start_tun(
    data_dir: *const c_char,
    auth_key: *const c_char,
    hostname: *const c_char,
    tun_fd: i32,
) {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return;
    };
    let auth_key = cstr_to_string(auth_key).filter(|key| !key.trim().is_empty());
    let hostname = cstr_to_string(hostname);
    start_login_inner(data_dir, auth_key, hostname, Some(tun_fd));
}

/// 预热启动（半预热）：启动内核与控制面传输/DERP/路径探测，但不注册控制面、不建 TUN。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_warm_start(data_dir: *const c_char, hostname: *const c_char) {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return;
    };
    let hostname = cstr_to_string(hostname);
    start_warm_inner(data_dir, hostname);
}

/// 把 TUN fd 挂载到预热中的内核并开始注册控制面；成功受理返回 1。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_attach_tun(tun_fd: i32) -> i32 {
    if tun_fd < 0 {
        return 0;
    }
    let state = core_state();
    *state.pending_tun_fd.lock().unwrap_or_else(|p| p.into_inner()) = Some(tun_fd);
    state.detach_requested.store(false, Ordering::SeqCst);
    state.attach_notify.notify_one();
    1
}

/// 卸载 TUN：停止数据面读写，但保留内核、控制面连接、DERP 与隧道会话（预热态，重连即挂回）。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_detach_tun() -> i32 {
    let state = core_state();
    state.active_tun_fd.store(-1, Ordering::SeqCst);
    stop_current_pump(state);
    state.detach_requested.store(true, Ordering::SeqCst);
    state.attach_notify.notify_one();
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_backup_identity(data_dir: *const c_char) -> i32 {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return 0;
    };
    let base = data_dir.trim_end_matches('/');
    let src = format!("{base}/{KEY_FILE_NAME}");
    let dst = format!("{base}/identity_backup.json");
    match std::fs::read(&src) {
        Ok(bytes) => match std::fs::write(&dst, bytes) {
            Ok(_) => 1,
            Err(_) => 0,
        },
        Err(_) => 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_restore_identity(data_dir: *const c_char) -> i32 {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return 0;
    };
    let base = data_dir.trim_end_matches('/');
    let src = format!("{base}/identity_backup.json");
    let dst = format!("{base}/{KEY_FILE_NAME}");
    match std::fs::read(&src) {
        Ok(bytes) => match std::fs::write(&dst, bytes) {
            Ok(_) => {
                // 身份变化后旧的 netmap 缓存不再适用。
                let _ = std::fs::remove_file(format!("{base}/netmap_cache.json"));
                1
            }
            Err(_) => 0,
        },
        Err(_) => 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_read_status_file(data_dir: *const c_char) -> *mut c_char {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return c_string("{}");
    };
    let text = std::fs::read_to_string(status_file_path(&data_dir)).unwrap_or_else(|_| "{}".to_string());
    c_string(&text)
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_clear_status_file(data_dir: *const c_char) {
    let Some(data_dir) = cstr_to_string(data_dir) else {
        return;
    };
    write_status_file(&data_dir, &CoreStatus::default());
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_status() -> *mut c_char {
    let json = {
        let shared = lock_shared();
        serde_json::to_string(&*shared).unwrap_or_else(|_| "{\"phase\":\"error\",\"error\":\"serialize\"}".to_string())
    };
    c_string(&json)
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_free_string(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    unsafe {
        let _ = CString::from_raw(ptr);
    }
}

/// 退出登录：停止内核并删除本机节点身份（下次登录重新走授权流程）。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_logout(data_dir: *const c_char) {
    ymesh_stop();
    if let Some(data_dir) = cstr_to_string(data_dir) {
        let base = data_dir.trim_end_matches('/');
        let _ = std::fs::remove_file(format!("{base}/{KEY_FILE_NAME}"));
        let _ = std::fs::remove_file(status_cache_path(&data_dir));
        let _ = std::fs::remove_file(format!("{base}/netmap_cache.json"));
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_stop() {
    let state = core_state();
    stop_current_pump(state);
    clear_warm_channels(state);
    state.active_tun_fd.store(-1, Ordering::SeqCst);
    state.attached.store(false, Ordering::SeqCst);
    state.detach_requested.store(false, Ordering::SeqCst);
    state.generation.fetch_add(1, Ordering::SeqCst);
    let previous = lock_device().take();
    if let Some(device) = previous {
        let log_dir = state.data_dir.lock().unwrap_or_else(|p| p.into_inner()).clone();
        state.runtime.spawn(async move {
            debug_log(&log_dir, "stop: graceful shutdown begin");
            let status = device.force_shutdown(None).await;
            debug_log(&log_dir, &format!("stop: graceful shutdown done {status:?}"));
        });
    }
    *lock_shared() = CoreStatus::default();
    publish_status();
}
