//! YMesh Rust core：基于官方 tailscale-rs 的薄封装，经 C ABI 暴露给鸿蒙 NAPI 层。
//!
//! 负责：登录（浏览器授权 URL / auth key）、预热运行时（控制面 + DERP/路径/隧道会话 + 按需挂载 TUN）、
//! 状态与设备缓存、身份备份/恢复以及退出登录清理。

use std::ffi::{CStr, CString, c_char};
use std::net::Ipv4Addr;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::SyncSender;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use tailscale::{AuthState, Config, Device, Error as TsError};

const KEY_FILE_NAME: &str = "tailscale_keys.json";
const BACKUP_FILE_NAME: &str = "identity_backup.json";
const CONFIG_TIMEOUT: Duration = Duration::from_secs(10);
const DEVICE_TIMEOUT: Duration = Duration::from_secs(30);
const AUTH_WAIT_TIMEOUT: Duration = Duration::from_secs(30);
const QUERY_TIMEOUT: Duration = Duration::from_secs(8);
const REFRESH_INTERVAL: Duration = Duration::from_secs(5);
/// 数据面通道容量（包数）：满时丢弃并计数，避免无界队列导致内存无限增长。
const PACKET_CHANNEL_CAPACITY: usize = 1024;
/// 缓存有效期：状态缓存 24 小时，netmap 缓存由上游按修改时间校验 24 小时。
const STATUS_CACHE_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// 预热期间向缓存中的在线对端发送路径探测包的最多轮数（每轮间隔 900ms，约 11 秒）。
const PROBE_MAX_ROUNDS: u32 = 12;
const PROBE_INTERVAL: Duration = Duration::from_millis(900);
/// FFI 入参长度上限，避免无界扫描与截断。
const MAX_DIR_LEN: usize = 4096;
const MAX_AUTH_KEY_LEN: usize = 1024;
const MAX_HOSTNAME_LEN: usize = 128;
/// TUN 挂载：等待预热运行时就绪与确认消费的超时。
const ATTACH_READY_TIMEOUT: Duration = Duration::from_secs(5);
const ATTACH_ACK_TIMEOUT: Duration = Duration::from_millis(2500);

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
    /// true 表示当前 authorized 来自上次会话的缓存预载，尚未经控制面确认。
    #[serde(default)]
    cached: bool,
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
            cached: false,
        }
    }
}

/// 状态缓存外层：绑定当前节点密钥身份与写入时间，避免换账号/过期后伪造「已连接」。
#[derive(Serialize, Deserialize)]
struct CachedStatusFile {
    #[serde(default)]
    identity: String,
    #[serde(default)]
    saved_at: u64,
    status: CoreStatus,
}

/// 等待预热主循环消费的 TUN 挂载请求。
struct PendingAttach {
    uplink_fd: OwnedFd,
    downlink_fd: OwnedFd,
    ack: SyncSender<bool>,
}

struct CoreState {
    runtime: tokio::runtime::Runtime,
    generation: AtomicU64,
    shared: Mutex<CoreStatus>,
    device: Mutex<Option<Device>>,
    data_dir: Mutex<String>,
    /// 预热模式下的 raw-overlay 上行入口（有界通道）。
    warm_in_tx: Mutex<Option<tokio::sync::mpsc::Sender<Vec<u8>>>>,
    /// 连接请求带来的自有 TUN fd 副本，等待预热运行时挂载并回执。
    pending_attach: Mutex<Option<PendingAttach>>,
    /// 唤醒预热循环去挂载 TUN。
    attach_notify: tokio::sync::Notify,
    /// 当前 TUN 上读线程的停止标记。
    pump_stop: Mutex<Option<Arc<AtomicBool>>>,
    /// 当前 TUN 上读线程句柄，detach/stop 时等待退出（关闭自有 fd）。
    uplink_thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// 当前挂载 TUN 的下行自有 fd 副本；None 表示未挂载。
    active_tun: Arc<Mutex<Option<OwnedFd>>>,
    /// 是否已挂载 TUN。
    attached: AtomicBool,
    /// 扩展请求卸载 TUN 的标记。
    detach_requested: AtomicBool,
    /// 串行化 attach/detach 对 TUN fd 的所有权变更。
    tun_op_lock: Mutex<()>,
    /// 预热运行时是否存活（设备已创建且主循环在运行）。
    warm_alive: Arc<AtomicBool>,
    /// 前台回到应用时请求立即刷新一次状态与延迟。
    force_refresh: AtomicBool,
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
        pending_attach: Mutex::new(None),
        attach_notify: tokio::sync::Notify::new(),
        pump_stop: Mutex::new(None),
        uplink_thread: Mutex::new(None),
        active_tun: Arc::new(Mutex::new(None)),
        attached: AtomicBool::new(false),
        detach_requested: AtomicBool::new(false),
        tun_op_lock: Mutex::new(()),
        warm_alive: Arc::new(AtomicBool::new(false)),
        force_refresh: AtomicBool::new(false),
    })
}

fn lock_unpoison<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn lock_shared() -> MutexGuard<'static, CoreStatus> {
    lock_unpoison(&core_state().shared)
}

fn lock_device() -> MutexGuard<'static, Option<Device>> {
    lock_unpoison(&core_state().device)
}

fn stop_current_pump(state: &'static CoreState) {
    if let Some(flag) = lock_unpoison(&state.pump_stop).take() {
        flag.store(true, Ordering::SeqCst);
    }
}

/// 停止上行读线程并等待退出，确保自有 fd 副本已关闭。
fn join_uplink(state: &'static CoreState) {
    if let Some(handle) = lock_unpoison(&state.uplink_thread).take() {
        let _ = handle.join();
    }
}

fn clear_active_tun(state: &'static CoreState) {
    *lock_unpoison(&state.active_tun) = None;
}

fn clear_warm_channels(state: &'static CoreState) {
    *lock_unpoison(&state.warm_in_tx) = None;
    *lock_unpoison(&state.pending_attach) = None;
}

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

fn keys_file_path(data_dir: &str) -> String {
    format!("{}/{}", data_dir.trim_end_matches('/'), KEY_FILE_NAME)
}

/// 对节点密钥内容做轻量指纹（FNV-1a 64），用于绑定状态/netmap 缓存的所属身份。
fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for byte in bytes {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

/// 当前节点身份指纹；密钥文件不存在时返回空串（视为无身份，缓存一律失效）。
fn file_identity(data_dir: &str) -> String {
    match std::fs::read(keys_file_path(data_dir)) {
        Ok(bytes) if !bytes.is_empty() => format!("{:016x}", fnv1a64(&bytes)),
        _ => String::new(),
    }
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// 原子写文件并设置 0600 权限（状态文件含授权链接、身份文件含节点私钥）。
fn write_file_atomic_secure(path: &str, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    static TMP_SEQ: AtomicU64 = AtomicU64::new(0);
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = format!("{path}.{}.{seq}.tmp", std::process::id());
    let result = (|| -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        std::fs::rename(&tmp, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

fn write_status_file(data_dir: &str, status: &CoreStatus) {
    if data_dir.is_empty() {
        return;
    }
    let json = serde_json::to_string(status)
        .unwrap_or_else(|_| "{\"phase\":\"error\",\"error\":\"serialize\"}".to_string());
    let _ = write_file_atomic_secure(&status_file_path(data_dir), json.as_bytes());
}

fn publish_status() {
    let state = core_state();
    let data_dir = lock_unpoison(&state.data_dir).clone();
    if data_dir.is_empty() {
        return;
    }
    let status = lock_shared().clone();
    write_status_file(&data_dir, &status);
    // 只缓存已确认（非预载）的真实授权状态，并绑定当前节点身份与时间戳。
    if status.phase == "authorized" && !status.cached && !status.ipv4.is_empty() {
        let identity = file_identity(&data_dir);
        if !identity.is_empty() {
            let file = CachedStatusFile {
                identity,
                saved_at: now_unix_secs(),
                status,
            };
            if let Ok(json) = serde_json::to_string(&file) {
                let _ = write_file_atomic_secure(&status_cache_path(&data_dir), json.as_bytes());
            }
        }
    }
}

fn read_cached_status(data_dir: &str) -> Option<CoreStatus> {
    let identity = file_identity(data_dir);
    if identity.is_empty() {
        return None;
    }
    let text = std::fs::read_to_string(status_cache_path(data_dir)).ok()?;
    let Ok(file) = serde_json::from_str::<CachedStatusFile>(&text) else {
        return None;
    };
    if file.identity != identity {
        return None;
    }
    let age = now_unix_secs().saturating_sub(file.saved_at);
    if file.saved_at == 0 || age > STATUS_CACHE_TTL.as_secs() {
        let _ = std::fs::remove_file(status_cache_path(data_dir));
        return None;
    }
    let cached = file.status;
    if cached.ipv4.is_empty() || cached.phase != "authorized" || cached.cached {
        return None;
    }
    Some(cached)
}

/// 预载上次确认过的状态供重连瞬间展示；标记 cached=true，界面须等待控制面确认。
fn preload_cached_status(data_dir: &str) {
    let Some(mut cached) = read_cached_status(data_dir) else {
        return;
    };
    cached.phase = "authorized".to_string();
    cached.cached = true;
    cached.auth_url.clear();
    cached.error.clear();
    *lock_shared() = cached;
    publish_status();
}

/// 删除状态缓存与 netmap 缓存（身份变化后旧的信任状态不再适用）。
fn remove_status_and_netmap_caches(data_dir: &str) {
    let base = data_dir.trim_end_matches('/');
    let _ = std::fs::remove_file(status_cache_path(data_dir));
    if let Ok(entries) = std::fs::read_dir(base) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with("netmap_cache") {
                let _ = std::fs::remove_file(entry.path());
            }
        }
    }
}

/// 退出登录清理：身份备份、状态/netmap 缓存与调试日志。
fn remove_logout_files(data_dir: &str) {
    let base = data_dir.trim_end_matches('/');
    remove_status_and_netmap_caches(data_dir);
    let _ = std::fs::remove_file(format!("{base}/{BACKUP_FILE_NAME}"));
    let _ = std::fs::remove_file(format!("{base}/core_debug.log"));
    let _ = std::fs::remove_file(format!("{base}/core_trace.log"));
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

/// 复制调用方 fd 为自有 fd（独立关闭，避免 fd 号复用后误写无关 fd）。
fn dup_fd(fd: RawFd) -> Option<OwnedFd> {
    if fd < 0 {
        return None;
    }
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags < 0 {
        return None;
    }
    let dup = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if dup < 0 {
        return None;
    }
    Some(unsafe { OwnedFd::from_raw_fd(dup) })
}

/// 写一个完整 IP 包到 TUN；TUN 是包设备，部分写/阻塞时整包丢弃而不是续写残余字节。
fn write_tun_packet(fd: RawFd, pkt: &[u8]) -> bool {
    let n = unsafe { libc::write(fd, pkt.as_ptr() as *const libc::c_void, pkt.len()) };
    n == pkt.len() as isize
}

/// 预热运行时的上行读取线程：从自有 TUN fd 读包送入 overlay（有界通道满时丢包并计数）。
fn spawn_tun_uplink(
    fd: OwnedFd,
    packets_in: tokio::sync::mpsc::Sender<Vec<u8>>,
    stop: Arc<AtomicBool>,
    log_dir: String,
) -> std::thread::JoinHandle<()> {
    std::thread::spawn(move || {
        let raw = fd.as_raw_fd();
        let mut buf = vec![0u8; 65536];
        let mut dropped: u64 = 0;
        loop {
            if stop.load(Ordering::SeqCst) {
                break;
            }
            let mut pfd = libc::pollfd {
                fd: raw,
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
            let n = unsafe { libc::read(raw, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
            if n > 0 {
                match packets_in.try_send(buf[..n as usize].to_vec()) {
                    Ok(()) => {}
                    Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                        dropped += 1;
                        if dropped == 1 || dropped % 1024 == 0 {
                            debug_log(&log_dir, &format!("tun uplink queue full, dropped={dropped}"));
                        }
                    }
                    Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => break,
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
        // fd 在此随线程结束关闭。
    })
}

/// 预热运行时的下行写线程：常驻读取 overlay 下行包，写入当前挂载的 TUN 自有 fd（未挂载时丢弃）。
fn spawn_tun_downlink(
    mut packets_out: tokio::sync::mpsc::Receiver<Vec<u8>>,
    active_tun: Arc<Mutex<Option<OwnedFd>>>,
    log_dir: String,
) {
    std::thread::spawn(move || {
        let mut write_errors: u64 = 0;
        while let Some(pkt) = packets_out.blocking_recv() {
            let guard = lock_unpoison(&active_tun);
            let Some(fd) = guard.as_ref() else {
                continue;
            };
            if !write_tun_packet(fd.as_raw_fd(), &pkt) {
                write_errors += 1;
                if write_errors == 1 || write_errors % 1024 == 0 {
                    debug_log(&log_dir, &format!("tun downlink write failed/dropped={write_errors}"));
                }
            }
        }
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
        shared.cached = false;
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
        shared.cached = false;
    }
    publish_status();
}

/// 刷新一次状态。返回 true 表示控制面可达且已确认授权；false 时保持上次状态不变（不伪造确认）。
async fn refresh_once(device: &Device, run_id: u64) -> bool {
    let ipv4 = match tokio::time::timeout(QUERY_TIMEOUT, device.ipv4_addr()).await {
        Ok(Ok(addr)) => addr.to_string(),
        _ => return false,
    };
    // 单项失败时保留已有值，避免界面数据被网络抖动清空。
    let self_node = match tokio::time::timeout(QUERY_TIMEOUT, device.self_node()).await {
        Ok(Ok(node)) => Some(node_to_summary(&node, -1)),
        _ => None,
    };
    let profile = match tokio::time::timeout(QUERY_TIMEOUT, device.self_profile()).await {
        Ok(Ok(profile)) => Some(profile),
        _ => None,
    };
    let peers = match tokio::time::timeout(QUERY_TIMEOUT, device.peers_with_latency()).await {
        Ok(Ok(list)) => Some(
            list.iter()
                .map(|(node, latency)| {
                    let ms = latency.map(|d| d.as_millis().min(i64::MAX as u128) as i64).unwrap_or(-1);
                    node_to_summary(node, ms)
                })
                .collect::<Vec<_>>(),
        ),
        _ => None,
    };
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return false;
    }
    {
        let mut shared = lock_shared();
        shared.phase = "authorized".to_string();
        shared.cached = false;
        shared.auth_url.clear();
        shared.error.clear();
        shared.ipv4 = ipv4;
        if let Some(node) = &self_node {
            shared.hostname = node.hostname.clone();
            shared.tailnet = node.tailnet.clone();
            shared.self_node = Some(node.clone());
        }
        if let Some(Some(profile)) = &profile {
            shared.login_name = profile.login_name.clone();
            shared.display_name = profile.display_name.clone().unwrap_or_default();
            shared.avatar_url = profile.profile_pic_url.clone().unwrap_or_default();
        }
        if let Some(list) = peers {
            shared.peers = list;
        }
    }
    publish_status();
    true
}

fn sanitize_hostname(raw: Option<String>) -> String {
    let Some(raw) = raw else {
        return "ymesh".to_string();
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return "ymesh".to_string();
    }
    let mut out = String::new();
    let mut last_dash = false;
    for ch in trimmed.chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_lowercase() || lower.is_ascii_digit() {
            out.push(lower);
            last_dash = false;
        } else if !last_dash && !out.is_empty() {
            out.push('-');
            last_dash = true;
        }
        if out.len() >= 63 {
            break;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    if out.is_empty() { "ymesh".to_string() } else { out }
}

fn netmap_cache_path_for(data_dir: &str) -> String {
    let identity = file_identity(data_dir);
    let tag = if identity.is_empty() {
        "none".to_string()
    } else {
        identity
    };
    format!("{}/netmap_cache_{}.json", data_dir.trim_end_matches('/'), tag)
}

/// 清理旧身份/过期 netmap 缓存，只保留当前身份对应的缓存文件。
fn prepare_netmap_cache(data_dir: &str, path: &str) {
    let base = data_dir.trim_end_matches('/');
    let current_name = path.rsplit('/').next().unwrap_or("").to_string();
    if let Ok(entries) = std::fs::read_dir(base) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy().to_string();
            if name.starts_with("netmap_cache") && name != current_name {
                let _ = std::fs::remove_file(entry.path());
            }
        }
    }
    if let Ok(meta) = std::fs::metadata(path) {
        let stale = meta
            .modified()
            .ok()
            .and_then(|m| m.elapsed().ok())
            .map(|age| age > STATUS_CACHE_TTL)
            .unwrap_or(true);
        if stale {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn configure_common(config: &mut Config, data_dir: &str, hostname: Option<String>) {
    config.client_name = Some("ymesh".to_string());
    config.requested_hostname = Some(sanitize_hostname(hostname));
    let cache_path = netmap_cache_path_for(data_dir);
    prepare_netmap_cache(data_dir, &cache_path);
    config.netmap_cache_path = Some(cache_path);
}

fn tighten_key_permissions(data_dir: &str) {
    let _ = std::fs::set_permissions(
        keys_file_path(data_dir),
        std::fs::Permissions::from_mode(0o600),
    );
}

async fn run_login(run_id: u64, data_dir: String, auth_key: Option<String>, hostname: Option<String>) {
    let state = core_state();
    cleanup_old_logs(&data_dir);
    let keys_path = keys_file_path(&data_dir);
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
    configure_common(&mut config, &data_dir, hostname);

    let device = match tokio::time::timeout(DEVICE_TIMEOUT, Device::new(&config, auth_key)).await {
        Ok(Ok(device)) => device,
        Ok(Err(err)) => {
            set_phase_error(run_id, &error_text(&err));
            return;
        }
        Err(_) => {
            set_phase_error(run_id, "network|device startup timeout");
            return;
        }
    };
    if state.generation.load(Ordering::SeqCst) != run_id {
        let _ = tokio::time::timeout(Duration::from_secs(2), device.shutdown(Some(Duration::from_secs(1)))).await;
        return;
    }
    tighten_key_permissions(&data_dir);
    *lock_device() = Some(device.clone());
    wait_authorized_and_refresh(&device, run_id, &data_dir).await;
}

/// 等待控制面授权完成并持续刷新状态（登录核心使用）。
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
                if url_text != last_url {
                    last_url = url_text.clone();
                    set_authorizing(run_id, &url_text);
                }
            }
            Ok(Err(err)) => {
                if state.generation.load(Ordering::SeqCst) != run_id {
                    return;
                }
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

/// 预热运行时：启动内核（控制面/DERP/路径/隧道会话），空闲态保持离线；收到 TUN fd 后挂载数据面
/// 并重新上线注册，卸载后回到离线预热态以保留会话供快速重连。
async fn run_warm(run_id: u64, data_dir: String, hostname: Option<String>) {
    let state = core_state();
    cleanup_old_logs(&data_dir);
    let keys_path = keys_file_path(&data_dir);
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
    configure_common(&mut config, &data_dir, hostname);
    // 预热运行时只建立控制面传输连接（TLS/Noise/HTTP2）与 DERP/路径能力，暂不注册上线：
    // 挂载 TUN 后直接复用这条连接注册，避免重连时再做一次完整拨号。
    config.defer_registration = true;

    let (in_tx, in_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(PACKET_CHANNEL_CAPACITY);
    let (out_tx, out_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(PACKET_CHANNEL_CAPACITY);
    *lock_unpoison(&state.warm_in_tx) = Some(in_tx);
    clear_active_tun(state);
    state.attached.store(false, Ordering::SeqCst);
    state.detach_requested.store(false, Ordering::SeqCst);
    *lock_unpoison(&state.pending_attach) = None;
    spawn_tun_downlink(out_rx, state.active_tun.clone(), data_dir.clone());
    config.tun_bridge = Some(tailscale::TunBridge {
        packets_in: Arc::new(tokio::sync::Mutex::new(in_rx)),
        packets_out: out_tx,
    });

    let device = match tokio::time::timeout(DEVICE_TIMEOUT, Device::new(&config, None)).await {
        Ok(Ok(device)) => device,
        Ok(Err(err)) => {
            if state.generation.load(Ordering::SeqCst) == run_id {
                state.warm_alive.store(false, Ordering::SeqCst);
                set_phase_error(run_id, &error_text(&err));
            }
            return;
        }
        Err(_) => {
            if state.generation.load(Ordering::SeqCst) == run_id {
                state.warm_alive.store(false, Ordering::SeqCst);
                set_phase_error(run_id, "network|warm startup timeout");
            }
            return;
        }
    };
    if state.generation.load(Ordering::SeqCst) != run_id {
        let _ = tokio::time::timeout(Duration::from_secs(2), device.shutdown(Some(Duration::from_secs(1)))).await;
        return;
    }
    tighten_key_permissions(&data_dir);
    *lock_device() = Some(device.clone());
    state.warm_alive.store(true, Ordering::SeqCst);

    // 预热态未注册控制面，天然保持本机在 tailnet 离线；挂载 TUN 时再注册上线。
    {
        let mut shared = lock_shared();
        shared.phase = "warm".to_string();
        shared.error.clear();
        shared.cached = false;
    }
    publish_status();
    debug_log(&data_dir, &format!("warm {run_id}: device ready"));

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
    let mut probe_rounds_left: u32 = PROBE_MAX_ROUNDS;

    let mut authorized = false;
    let mut last_url = String::new();
    let mut attach_started: Option<Instant> = None;
    let mut last_probe: Option<Instant> = None;
    let mut last_live_probe: Option<Instant> = None;
    let mut last_refresh: Option<Instant> = None;
    let mut last_netmap: Option<Instant> = None;
    let mut refresh_failures: u32 = 0;
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            stop_current_pump(state);
            clear_active_tun(state);
            if state.generation.load(Ordering::SeqCst) == run_id {
                state.warm_alive.store(false, Ordering::SeqCst);
            }
            return;
        }

        // 挂载 TUN（与 detach 串行化，确保 fd 所有权清晰）
        let pending = lock_unpoison(&state.pending_attach).take();
        if let Some(attach) = pending {
            let _guard = lock_unpoison(&state.tun_op_lock);
            let tx = lock_unpoison(&state.warm_in_tx).clone();
            if let Some(tx) = tx {
                state.detach_requested.store(false, Ordering::SeqCst);
                stop_current_pump(state);
                // 旧上行线程收到停止标记后会在 poll 周期内退出并关闭自身 fd，这里不阻塞异步线程。
                let _ = lock_unpoison(&state.uplink_thread).take();
                let stop = Arc::new(AtomicBool::new(false));
                *lock_unpoison(&state.pump_stop) = Some(stop.clone());
                let uplink = spawn_tun_uplink(attach.uplink_fd, tx, stop, data_dir.clone());
                *lock_unpoison(&state.uplink_thread) = Some(uplink);
                *lock_unpoison(&state.active_tun) = Some(attach.downlink_fd);
                state.attached.store(true, Ordering::SeqCst);
                authorized = false;
                last_url.clear();
                attach_started = Some(Instant::now());
                refresh_failures = 0;
                preload_cached_status(&data_dir);
                last_refresh = None;
                let online_device = device.clone();
                let online_dir = data_dir.clone();
                tokio::spawn(async move {
                    let res = tokio::time::timeout(Duration::from_secs(8), online_device.go_online()).await;
                    debug_log(&online_dir, &format!("warm: go_online result={res:?}"));
                });
                debug_log(&data_dir, &format!("warm {run_id}: attached tun"));
                let _ = attach.ack.send(true);
            } else {
                let _ = attach.ack.send(false);
            }
        }

        // 卸载 TUN（断开连接，保持内核离线预热）
        if state.detach_requested.swap(false, Ordering::SeqCst) {
            stop_current_pump(state);
            clear_active_tun(state);
            if state.attached.swap(false, Ordering::SeqCst) {
                authorized = false;
                last_url.clear();
                attach_started = None;
                refresh_failures = 0;
                {
                    let mut shared = lock_shared();
                    shared.phase = "warm".to_string();
                    shared.error.clear();
                    shared.cached = false;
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
                    let settling = attach_started
                        .map(|t| t.elapsed() < Duration::from_secs(6))
                        .unwrap_or(false);
                    if !settling {
                        set_phase_error(run_id, &error_text(&err));
                        authorized = false;
                    }
                }
                Err(_) => {}
            }
        }

        if attached && authorized {
            let forced = state.force_refresh.swap(false, Ordering::SeqCst);
            if forced {
                last_live_probe = None;
            }
            let due = forced || last_refresh.map(|t| t.elapsed() >= REFRESH_INTERVAL).unwrap_or(true);
            if due {
                let confirmed = refresh_once(&device, run_id).await;
                last_refresh = Some(Instant::now());
                if confirmed {
                    refresh_failures = 0;
                } else {
                    refresh_failures += 1;
                    if refresh_failures >= 3 {
                        set_phase_error(run_id, "network|refresh timeout");
                        authorized = false;
                        refresh_failures = 0;
                    }
                }
                if confirmed && (forced || last_netmap.map(|t| t.elapsed() >= Duration::from_secs(15)).unwrap_or(true)) {
                    let _ = tokio::time::timeout(QUERY_TIMEOUT, device.refresh_netmap()).await;
                    last_netmap = Some(Instant::now());
                }
            }
            // 周期发送极小的 UDP:9 保活探测包：触发上游路径发现测量各在线对端 RTT，
            // 否则空闲会话没有出站流量时延迟始终为空。
            let live_due = last_live_probe
                .map(|t| t.elapsed() >= Duration::from_secs(5))
                .unwrap_or(true);
            if live_due {
                let (src, targets) = {
                    let shared = lock_shared();
                    let src = shared.ipv4.parse::<Ipv4Addr>().ok();
                    let targets = shared
                        .peers
                        .iter()
                        .filter(|peer| peer.online)
                        .filter_map(|peer| peer.ipv4.parse::<Ipv4Addr>().ok())
                        .collect::<Vec<_>>();
                    (src, targets)
                };
                if let (Some(src), Some(tx)) = (src, lock_unpoison(&state.warm_in_tx).clone()) {
                    for dst in &targets {
                        if *dst != src {
                            let _ = tx.try_send(build_warm_probe(src, *dst));
                        }
                    }
                }
                last_live_probe = Some(Instant::now());
            }
        } else if !attached && probe_rounds_left > 0 {
            let due = last_probe.map(|t| t.elapsed() >= PROBE_INTERVAL).unwrap_or(true);
            if due {
                if let (Some(src), Some(tx)) =
                    (src, lock_unpoison(&state.warm_in_tx).clone())
                {
                    if !targets.is_empty() {
                        for dst in &targets {
                            let _ = tx.try_send(build_warm_probe(src, *dst));
                        }
                    }
                }
                probe_rounds_left = probe_rounds_left.saturating_sub(1);
                last_probe = Some(Instant::now());
            }
        }

        let _ = tokio::time::timeout(Duration::from_millis(200), state.attach_notify.notified()).await;
    }
}

/// 等待上一代内核优雅关闭（最多 6 秒）。返回是否已确认关闭。
fn shutdown_previous_device(state: &'static CoreState, wait: bool) -> bool {
    let previous = lock_device().take();
    let Some(device) = previous else {
        return true;
    };
    let log_dir = lock_unpoison(&state.data_dir).clone();
    let (tx, rx) = std::sync::mpsc::sync_channel::<()>(1);
    state.runtime.spawn(async move {
        debug_log(&log_dir, "stop: graceful shutdown begin");
        let status = tokio::time::timeout(Duration::from_secs(5), device.force_shutdown(None)).await;
        debug_log(&log_dir, &format!("stop: graceful shutdown done {status:?}"));
        let _ = tx.try_send(());
    });
    if wait {
        rx.recv_timeout(Duration::from_secs(6)).is_ok()
    } else {
        true
    }
}

fn reset_tun_state(state: &'static CoreState) {
    let _guard = lock_unpoison(&state.tun_op_lock);
    stop_current_pump(state);
    join_uplink(state);
    clear_warm_channels(state);
    clear_active_tun(state);
    state.attached.store(false, Ordering::SeqCst);
    state.detach_requested.store(false, Ordering::SeqCst);
    state.warm_alive.store(false, Ordering::SeqCst);
    state.force_refresh.store(false, Ordering::SeqCst);
}

fn start_warm_inner(data_dir: String, hostname: Option<String>) {
    let state = core_state();
    reset_tun_state(state);
    let _ = shutdown_previous_device(state, true);
    let run_id = state.generation.fetch_add(1, Ordering::SeqCst) + 1;
    *lock_unpoison(&state.data_dir) = data_dir.clone();
    *lock_shared() = CoreStatus { phase: "starting".to_string(), ..Default::default() };
    publish_status();
    state.runtime.spawn(run_warm(run_id, data_dir, hostname));
}

fn start_login_inner(data_dir: String, auth_key: Option<String>, hostname: Option<String>) {
    let state = core_state();
    reset_tun_state(state);
    let _ = shutdown_previous_device(state, true);
    let run_id = state.generation.fetch_add(1, Ordering::SeqCst) + 1;
    *lock_unpoison(&state.data_dir) = data_dir.clone();
    *lock_shared() = CoreStatus { phase: "starting".to_string(), ..Default::default() };
    publish_status();
    state.runtime.spawn(run_login(run_id, data_dir, auth_key, hostname));
}

fn c_string(text: &str) -> *mut c_char {
    match CString::new(text) {
        Ok(value) => value.into_raw(),
        Err(_) => CString::new("{\"phase\":\"error\",\"error\":\"nul\"}").unwrap().into_raw(),
    }
}

fn cstr_to_string_limited(ptr: *const c_char, max_len: usize) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let bytes = unsafe { CStr::from_ptr(ptr) }.to_bytes();
    if bytes.len() > max_len {
        return None;
    }
    std::str::from_utf8(bytes).ok().map(|value| value.to_string())
}

/// FFI 边界统一捕获 panic，防止 unwind 穿越 C ABI 直接终止扩展进程。
fn ffi_guard<R>(default: R, f: impl FnOnce() -> R) -> R {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(value) => value,
        Err(_) => default,
    }
}

fn valid_auth_key(key: &str) -> bool {
    key.starts_with("tskey-auth-") && key.len() <= MAX_AUTH_KEY_LEN && !key.chars().any(|c| c.is_control())
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_core_version() -> *const c_char {
    c"0.1.0-tailscale-rs-0.8.0".as_ptr()
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_login_start(data_dir: *const c_char, auth_key: *const c_char, hostname: *const c_char) {
    ffi_guard((), || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return;
        };
        let hostname = cstr_to_string_limited(hostname, MAX_HOSTNAME_LEN);
        let key_text = cstr_to_string_limited(auth_key, MAX_AUTH_KEY_LEN);
        let auth_key = match key_text {
            Some(text) if !text.trim().is_empty() => {
                let trimmed = text.trim().to_string();
                if !valid_auth_key(&trimmed) {
                    // 非法 auth key 明确报错，而不是静默退化成交互式登录。
                    let state = core_state();
                    reset_tun_state(state);
                    let _ = shutdown_previous_device(state, true);
                    let _ = state.generation.fetch_add(1, Ordering::SeqCst);
                    *lock_unpoison(&state.data_dir) = data_dir;
                    *lock_shared() = CoreStatus {
                        phase: "error".to_string(),
                        error: "authkey_rejected|invalid auth key format".to_string(),
                        ..Default::default()
                    };
                    publish_status();
                    return;
                }
                Some(trimmed)
            }
            _ => None,
        };
        start_login_inner(data_dir, auth_key, hostname);
    });
}

/// 预热启动：启动内核与控制面连接能力（不建 TUN、空闲保持离线），供按需挂载 TUN 快速重连。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_warm_start(data_dir: *const c_char, hostname: *const c_char) {
    ffi_guard((), || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return;
        };
        let hostname = cstr_to_string_limited(hostname, MAX_HOSTNAME_LEN);
        start_warm_inner(data_dir, hostname);
    });
}

/// 把 TUN fd 复制为自有副本并挂载到预热中的内核；等待预热运行时就绪且确认消费后返回 1。
/// 调用方在调用返回后仍拥有并负责关闭自己的 fd。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_attach_tun(tun_fd: i32) -> i32 {
    ffi_guard(0, || {
        if tun_fd < 0 {
            return 0;
        }
        let state = core_state();
        if state.generation.load(Ordering::SeqCst) == 0 {
            return 0;
        }
        let Some(uplink_fd) = dup_fd(tun_fd) else {
            return 0;
        };
        let Some(downlink_fd) = dup_fd(tun_fd) else {
            return 0;
        };
        let deadline = Instant::now() + ATTACH_READY_TIMEOUT;
        while !state.warm_alive.load(Ordering::SeqCst) {
            if Instant::now() >= deadline || state.generation.load(Ordering::SeqCst) == 0 {
                return 0;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let (tx, rx) = std::sync::mpsc::sync_channel::<bool>(1);
        *lock_unpoison(&state.pending_attach) = Some(PendingAttach {
            uplink_fd,
            downlink_fd,
            ack: tx,
        });
        state.detach_requested.store(false, Ordering::SeqCst);
        state.attach_notify.notify_one();
        match rx.recv_timeout(ATTACH_ACK_TIMEOUT) {
            Ok(true) => 1,
            _ => {
                *lock_unpoison(&state.pending_attach) = None;
                0
            }
        }
    })
}

/// 卸载 TUN：停止并等待上行读取线程退出、关闭自有下行 fd；保留内核与隧道会话供快速重连。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_detach_tun() -> i32 {
    ffi_guard(0, || {
        let state = core_state();
        {
            let _guard = lock_unpoison(&state.tun_op_lock);
            state.detach_requested.store(true, Ordering::SeqCst);
            stop_current_pump(state);
            join_uplink(state);
            clear_active_tun(state);
            *lock_unpoison(&state.pending_attach) = None;
            state.attached.store(false, Ordering::SeqCst);
        }
        state.attach_notify.notify_one();
        1
    })
}

fn validate_identity_bytes(bytes: &[u8]) -> bool {
    if bytes.is_empty() || bytes.len() > 1024 * 1024 {
        return false;
    }
    match serde_json::from_slice::<serde_json::Value>(bytes) {
        Ok(serde_json::Value::Object(map)) => !map.is_empty(),
        _ => false,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_backup_identity(data_dir: *const c_char) -> i32 {
    ffi_guard(0, || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return 0;
        };
        let src = keys_file_path(&data_dir);
        let dst = format!("{}/{}", data_dir.trim_end_matches('/'), BACKUP_FILE_NAME);
        match std::fs::read(&src) {
            Ok(bytes) if validate_identity_bytes(&bytes) => {
                match write_file_atomic_secure(&dst, &bytes) {
                    Ok(_) => 1,
                    Err(_) => 0,
                }
            }
            _ => 0,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_restore_identity(data_dir: *const c_char) -> i32 {
    ffi_guard(0, || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return 0;
        };
        let state = core_state();
        // 先停稳内核再替换身份，避免旧内核回写密钥或缓存。
        let _ = stop_inner(true);
        let src = format!("{}/{}", data_dir.trim_end_matches('/'), BACKUP_FILE_NAME);
        let bytes = match std::fs::read(&src) {
            Ok(bytes) if validate_identity_bytes(&bytes) => bytes,
            _ => return 0,
        };
        let dst = keys_file_path(&data_dir);
        if write_file_atomic_secure(&dst, &bytes).is_err() {
            return 0;
        }
        // 身份变化后旧状态/netmap 缓存不再适用（保留备份本身以便重复恢复）。
        remove_status_and_netmap_caches(&data_dir);
        write_status_file(&data_dir, &CoreStatus::default());
        {
            let mut shared = lock_shared();
            *shared = CoreStatus::default();
        }
        let _ = state;
        1
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_read_status_file(data_dir: *const c_char) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return c_string("{}");
        };
        let text = std::fs::read_to_string(status_file_path(&data_dir)).unwrap_or_else(|_| "{}".to_string());
        c_string(&text)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_status() -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        let json = {
            let shared = lock_shared();
            serde_json::to_string(&*shared).unwrap_or_else(|_| "{\"phase\":\"error\",\"error\":\"serialize\"}".to_string())
        };
        c_string(&json)
    })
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

fn stop_inner(wait: bool) -> bool {
    let state = core_state();
    reset_tun_state(state);
    state.generation.fetch_add(1, Ordering::SeqCst);
    let done = shutdown_previous_device(state, wait);
    *lock_shared() = CoreStatus::default();
    publish_status();
    done
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_stop() {
    ffi_guard((), || {
        let _ = stop_inner(false);
    });
}

/// 请求立即刷新一次状态与延迟测量（前台回到应用时调用）；返回 1 表示已受理。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_refresh_now() -> i32 {
    ffi_guard(0, || {
        let state = core_state();
        if state.generation.load(Ordering::SeqCst) == 0 {
            return 0;
        }
        state.force_refresh.store(true, Ordering::SeqCst);
        state.attach_notify.notify_one();
        1
    })
}

/// 停止内核并等待力关闭完成；返回 1 表示已确认（无运行中内核也算完成）。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_stop_and_wait() -> i32 {
    ffi_guard(0, || if stop_inner(true) { 1 } else { 0 })
}

/// 退出登录：停止内核并等待完成，删除本机节点身份、备份、状态/设备缓存与调试日志。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_logout(data_dir: *const c_char) {
    ffi_guard((), || {
        let _ = stop_inner(true);
        if let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) {
            let _ = std::fs::remove_file(keys_file_path(&data_dir));
            remove_logout_files(&data_dir);
            let _ = std::fs::remove_file(status_file_path(&data_dir));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn warm_probe_is_well_formed_udp_packet() {
        let pkt = build_warm_probe(Ipv4Addr::new(100, 64, 0, 1), Ipv4Addr::new(100, 64, 0, 2));
        assert_eq!(pkt.len(), 28);
        assert_eq!(pkt[0], 0x45);
        assert_eq!(pkt[9], 17);
        assert_eq!(&pkt[12..16], &[100, 64, 0, 1]);
        assert_eq!(&pkt[16..20], &[100, 64, 0, 2]);
        assert_eq!(&pkt[22..24], &9u16.to_be_bytes());
        assert_eq!(&pkt[24..26], &8u16.to_be_bytes());
    }

    #[test]
    fn hostname_is_sanitized() {
        assert_eq!(sanitize_hostname(None), "ymesh");
        assert_eq!(sanitize_hostname(Some("  ".to_string())), "ymesh");
        assert_eq!(sanitize_hostname(Some("HUAWEI Pura X View".to_string())), "huawei-pura-x-view");
        assert_eq!(sanitize_hostname(Some("--bad__name!!--".to_string())), "bad-name");
        let long = "a".repeat(100);
        assert!(sanitize_hostname(Some(long)).len() <= 63);
    }

    #[test]
    fn auth_key_validation() {
        assert!(valid_auth_key("tskey-auth-abc123"));
        assert!(!valid_auth_key("tskey-api-abc"));
        assert!(!valid_auth_key("tskey-auth-\n"));
        assert!(!valid_auth_key(&"tskey-".to_string().repeat(400)));
    }

    #[test]
    fn identity_validation_rejects_garbage() {
        assert!(!validate_identity_bytes(b""));
        assert!(!validate_identity_bytes(b"not json"));
        assert!(!validate_identity_bytes(b"{}"));
        assert!(!validate_identity_bytes(b"[1,2,3]"));
        assert!(validate_identity_bytes(br#"{"key_state":{}}"#));
    }

    #[test]
    fn fnv_hash_is_stable() {
        assert_eq!(fnv1a64(b""), 0xcbf29ce484222325);
        assert_ne!(fnv1a64(b"a"), fnv1a64(b"b"));
    }
}
