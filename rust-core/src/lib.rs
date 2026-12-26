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

mod machine_identity;

use serde::{Deserialize, Serialize};
use tailscale::{AuthState, Config, Device, Error as TsError};

const KEY_FILE_NAME: &str = "tailscale_keys.json";
const BACKUP_FILE_NAME: &str = "identity_backup.json";
const CONFIG_TIMEOUT: Duration = Duration::from_secs(10);
const DEVICE_TIMEOUT: Duration = Duration::from_secs(30);
const AUTH_WAIT_TIMEOUT: Duration = Duration::from_secs(30);
/// 浏览器授权等待总期限：超过后明确失败，不能无限等待授权。
const AUTH_TOTAL_TIMEOUT: Duration = Duration::from_secs(10 * 60);
/// 已挂载后等待授权的总期限（通常使用已有节点密钥，应立即完成）。
const ATTACH_AUTH_TIMEOUT: Duration = Duration::from_secs(60);
const QUERY_TIMEOUT: Duration = Duration::from_secs(8);
const REFRESH_INTERVAL: Duration = Duration::from_secs(5);
const FIRST_MAP_WAIT: Duration = Duration::from_millis(450);
const FIRST_REFRESH_RETRY: Duration = Duration::from_millis(400);
/// 数据面通道容量（包数）：满时丢弃并计数，避免无界队列导致内存无限增长。
const PACKET_CHANNEL_CAPACITY: usize = 1024;
/// 缓存有效期：状态缓存 24 小时，netmap 缓存由上游按修改时间校验 24 小时。
const STATUS_CACHE_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// 连接建立后按需、有上限地向在线对端采样 RTT（仅已挂载且已确认授权时）。
const PROBE_INTERVAL: Duration = Duration::from_secs(30);
const PROBE_MAX_TARGETS: usize = 8;
const MAX_SESSION_LEN: usize = 64;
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
    /// 三态在线状态：online / offline / unknown（上游 Unknown 不能当作离线）。
    status: String,
    last_seen: String,
    key_expiry: String,
    tailnet: String,
    latency_ms: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct KeyFileShape {
    key_state: tailscale::keys::PersistState,
}

#[derive(Serialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
struct ConnectTiming {
    registration_ms: u64,
    stream_open_ms: u64,
    first_map_ms: u64,
    // None 表示直接复用了实时首包，没有追加主动查询。
    query_ms: Option<u64>,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct CoreStatus {
    // 只供本次挂载诊断，读取磁盘缓存时不继承。
    #[serde(skip_deserializing, skip_serializing_if = "Option::is_none")]
    connect_timing: Option<ConnectTiming>,
    phase: String,
    auth_url: String,
    error: String,
    ipv4: String,
    hostname: String,
    tailnet: String,
    #[serde(default)]
    profile_verified: bool,
    login_name: String,
    display_name: String,
    avatar_url: String,
    self_node: Option<NodeSummary>,
    peers: Vec<NodeSummary>,
    /// true 表示当前 authorized 来自上次会话的缓存预载，尚未经控制面确认。
    #[serde(default)]
    cached: bool,
    /// 当前挂载的 TUN 会话标识（与连接操作标识一致）；未挂载时为空。
    #[serde(default)]
    session: String,
    /// 当前是否有活动 TUN 挂载。
    #[serde(default)]
    attached: bool,
    /// 控制面暂时不可达但本机数据通道仍在：状态标记陈旧，而不是判定隧道失效。
    #[serde(default)]
    stale: bool,
    /// 最后一次经控制面新鲜确认（非缓存）的时间戳（Unix 毫秒）。
    #[serde(default)]
    updated_at_ms: u64,
    /// 内核状态发布心跳（Unix 毫秒）：每次写状态文件时刷新，用于区分「核心循环存活」与「控制面同步新鲜度」。
    #[serde(default)]
    heartbeat_ms: u64,
    /// 对端列表最后一次成功刷新的时间戳（Unix 毫秒）；只在本轮确实取得对端列表（含空列表）时推进。
    #[serde(default)]
    peers_synced_at_ms: u64,
}

impl Default for CoreStatus {
    fn default() -> Self {
        Self {
            connect_timing: None,
            phase: "idle".to_string(),
            auth_url: String::new(),
            error: String::new(),
            ipv4: String::new(),
            hostname: String::new(),
            tailnet: String::new(),
            profile_verified: false,
            login_name: String::new(),
            display_name: String::new(),
            avatar_url: String::new(),
            self_node: None,
            peers: Vec::new(),
            cached: false,
            session: String::new(),
            attached: false,
            stale: false,
            updated_at_ms: 0,
            heartbeat_ms: 0,
            peers_synced_at_ms: 0,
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
    seq: u64,
    mount_seq: u64,
    session: String,
    uplink_fd: OwnedFd,
    downlink_fd: OwnedFd,
    ack: SyncSender<bool>,
}

/// 记录上一代内核关闭过程，避免 device 被 take 后重试误判为已停稳。
#[derive(Default)]
struct ShutdownSlot {
    in_progress: bool,
    last_ok: bool,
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
    /// 上一代内核优雅关闭的进行中/结果状态。
    shutdown: Mutex<ShutdownSlot>,
    shutdown_cv: std::sync::Condvar,
    /// 串行化启动/停止生命周期切换，避免多个代次同时初始化与清理全局资源。
    lifecycle: Mutex<()>,
    identity_lease: Mutex<Option<std::fs::File>>,
    /// 已启动但尚未结束的启动/运行任务数量。
    tasks: Mutex<usize>,
    task_cv: std::sync::Condvar,
    /// 代次变更广播：任务可据此取消正在等待的配置/设备创建，快速退出旧代次。
    gen_watch: tokio::sync::watch::Sender<u64>,
    /// 当前 TUN 挂载代次：每次 attach/detach 递增，上下线任务与刷新结果按此绑定。
    mount_seq: AtomicU64,
}

fn core_state() -> &'static CoreState {
    static CORE: OnceLock<CoreState> = OnceLock::new();
    CORE.get_or_init(|| {
        let (gen_tx, _gen_rx) = tokio::sync::watch::channel(0u64);
        CoreState {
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
        shutdown: Mutex::new(ShutdownSlot { in_progress: false, last_ok: true }),
        shutdown_cv: std::sync::Condvar::new(),
        lifecycle: Mutex::new(()),
        identity_lease: Mutex::new(None),
        tasks: Mutex::new(0),
        task_cv: std::sync::Condvar::new(),
        gen_watch: gen_tx,
        mount_seq: AtomicU64::new(0),
    }
    })
}

fn bump_generation(state: &'static CoreState) -> u64 {
    let next = state.generation.fetch_add(1, Ordering::SeqCst) + 1;
    // 启动发生在订阅之前，零订阅者时也必须保留新代次。
    state.gen_watch.send_replace(next);
    next
}

async fn wait_generation_change(mut rx: tokio::sync::watch::Receiver<u64>, run_id: u64) {
    loop {
        if *rx.borrow() != run_id {
            return;
        }
        if rx.changed().await.is_err() {
            return;
        }
    }
}

struct TaskGuard {
    state: &'static CoreState,
}

impl Drop for TaskGuard {
    fn drop(&mut self) {
        let mut active = lock_unpoison(&self.state.tasks);
        *active = active.saturating_sub(1);
        self.state.task_cv.notify_all();
    }
}

fn spawn_tracked<F>(state: &'static CoreState, fut: F)
where
    F: std::future::Future<Output = ()> + Send + 'static,
{
    {
        let mut active = lock_unpoison(&state.tasks);
        *active += 1;
    }
    state.runtime.spawn(async move {
        let _guard = TaskGuard { state };
        fut.await;
    });
}

fn wait_tasks(state: &'static CoreState, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    let mut active = lock_unpoison(&state.tasks);
    while *active > 0 {
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        let (guard, res) = state
            .task_cv
            .wait_timeout(active, deadline.saturating_duration_since(now))
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        active = guard;
        if res.timed_out() && *active > 0 {
            return false;
        }
    }
    true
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

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis().min(u64::MAX as u128) as u64)
        .unwrap_or(0)
}

/// 原子替换后同步父目录，降低掉电/异常退出后文件名丢失窗口。
fn sync_parent_dir(path: &str) {
    if let Some(parent) = std::path::Path::new(path).parent() {
        if let Ok(dir) = std::fs::File::open(parent) {
            let _ = dir.sync_all();
        }
    }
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
    // 共享状态文件不落授权链接：浏览器授权 URL 只在当前 UI 进程内存与内核状态中存在。
    let mut redacted = status.clone();
    redacted.auth_url.clear();
    redacted.heartbeat_ms = now_unix_ms();
    let json = serde_json::to_string(&redacted)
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
    if file.saved_at == 0 || file.saved_at > now_unix_secs() || age > STATUS_CACHE_TTL.as_secs() {
        return None;
    }
    let cached = file.status;
    if cached.ipv4.is_empty() || cached.phase != "authorized" || cached.cached {
        return None;
    }
    Some(cached)
}

/// 预载上次确认过的状态供重连瞬间展示；标记 cached=true 且绑定本次挂载会话，
/// 不携带旧会话/旧确认时间，界面须同时取得本次 ACK 与新的控制面确认才能显示已连接。
fn preload_cached_status(data_dir: &str, session: &str) {
    let Some(mut cached) = read_cached_status(data_dir) else {
        return;
    };
    cached.phase = "authorized".to_string();
    cached.cached = true;
    cached.session = session.to_string();
    cached.attached = true;
    cached.stale = false;
    cached.updated_at_ms = 0;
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
    let status = if status_text == "online" {
        "online"
    } else if status_text.starts_with("offline") {
        "offline"
    } else {
        "unknown"
    }
    .to_string();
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
        status,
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

/// 一轮刷新中可独立判定的证据：控制面有效更新、本机节点/IP、资料与对端列表。
#[derive(Default, Clone)]
struct RefreshEvidence {
    /// Some(节点) 表示 refresh_snapshot 确实返回了有效更新；None（未注册、失败、无更新）不算确认。
    control_node: Option<NodeSummary>,
    ipv4: Option<String>,
    profile: Option<(String, String, String)>,
    /// Some(list) 表示对端查询成功（空列表也是有效结果）；None 表示失败，须保留旧列表与旧同步时间。
    peers: Option<Vec<NodeSummary>>,
}

/// 把一轮刷新证据应用到状态：没有有效控制面更新时不推进任何时间、不清除 cached/stale；
/// 对端列表只在本次查询成功时替换并推进 peers_synced_at_ms。
fn apply_refresh_evidence(shared: &mut CoreStatus, evidence: &RefreshEvidence, now: u64) -> bool {
    let Some(node) = evidence.control_node.clone() else {
        return false;
    };
    let Some(ipv4) = evidence.ipv4.clone().filter(|ip| !ip.is_empty()) else {
        return false;
    };
    shared.phase = "authorized".to_string();
    shared.cached = false;
    shared.stale = false;
    shared.auth_url.clear();
    shared.error.clear();
    shared.ipv4 = ipv4;
    shared.updated_at_ms = now;
    shared.hostname = node.hostname.clone();
    shared.tailnet = node.tailnet.clone();
    shared.self_node = Some(node);
    // 不把旧资料与本次新网络拼成管理授权。
    shared.profile_verified = evidence.profile.as_ref().is_some_and(|p| !p.0.is_empty())
        && shared.self_node.as_ref().is_some_and(|node| {
            !node.id.is_empty() && !node.tailnet.is_empty() && node.ipv4 == shared.ipv4
        });
    if let Some((login, display, avatar)) = &evidence.profile {
        shared.login_name = login.clone();
        shared.display_name = display.clone();
        shared.avatar_url = avatar.clone();
    }
    if let Some(list) = &evidence.peers {
        shared.peers = list.clone();
        shared.peers_synced_at_ms = now;
    }
    true
}

fn initial_map_fresh(start: Instant, received: Instant, now: Instant) -> bool {
    received >= start && received <= now && now.duration_since(received) <= Duration::from_secs(2)
}

fn refresh_due(elapsed: Option<Duration>, confirmed: bool, forced: bool) -> bool {
    let interval = if confirmed { REFRESH_INTERVAL } else { FIRST_REFRESH_RETRY };
    forced || elapsed.is_none_or(|age| age >= interval)
}

/// 取本次上线后第一份实时完整响应。优先用上线时打开的流的首包：等满 FIRST_MAP_WAIT 仍未到，
/// 或首包不合格，就追加一次主动查询，并继续等首包，谁先合格用谁。
/// 建流、首包和查询共用 QUERY_TIMEOUT，不能把多次超时串联起来。
async fn first_snapshot<T, E>(
    open: impl Future<Output = Result<Option<tokio::sync::oneshot::Receiver<T>>, E>>,
    accept: impl Fn(&T) -> bool,
    query: impl Future<Output = Option<T>>,
    timing: &mut ConnectTiming,
) -> Option<T> {
    use tokio::time::Instant;
    let ms_since = |start: Instant| start.elapsed().as_millis() as u64;
    let race = async {
        let start = Instant::now();
        let receiver = open.await;
        timing.stream_open_ms = ms_since(start);

        let body = Instant::now();
        let mut first = std::pin::pin!(async {
            let Ok(Some(receiver)) = receiver else { return None };
            receiver.await.ok().filter(|map| accept(map))
        });
        let early = tokio::time::timeout(FIRST_MAP_WAIT, &mut first).await;
        timing.first_map_ms = ms_since(body);
        let mut first_pending = early.is_err();
        if let Ok(Some(map)) = early {
            return Some(map);
        }

        let asked = Instant::now();
        let mut query = std::pin::pin!(query);
        let mut query_pending = true;
        let found = loop {
            tokio::select! {
                map = &mut first, if first_pending => {
                    first_pending = false;
                    timing.first_map_ms = ms_since(body);
                    if map.is_some() { break map; }
                }
                map = &mut query, if query_pending => {
                    query_pending = false;
                    if map.is_some() { break map; }
                }
                else => break None,
            }
        };
        timing.query_ms = Some(ms_since(asked));
        found
    };
    tokio::time::timeout(QUERY_TIMEOUT, race).await.ok().flatten()
}

/// 首次确认优先消费本次注册的实时完整响应。磁盘回放、旧挂载、增量及强制刷新不走此路径。
async fn refresh_once(
    device: &Device,
    run_id: u64,
    expected_mount: Option<u64>,
    initial_since: Option<Instant>,
) -> bool {
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return false;
    }
    let now = now_unix_ms();
    let mut timing = ConnectTiming::default();
    let query = async { device.refresh_snapshot().await.ok().flatten().map(Arc::new) };
    let snapshot = if let Some(start) = initial_since {
        timing.registration_ms = start.elapsed().as_millis() as u64;
        let accept = |(received, map): &(Instant, Arc<tailscale::StateUpdate>)| {
            initial_map_fresh(start, *received, Instant::now())
                && map.node.is_some()
                && map.self_profile.as_ref().is_some_and(|p| !p.login_name.is_empty())
                && matches!(map.peer_update.as_ref(), Some(tailscale::PeerUpdate::Full(_)))
        };
        let query = async { query.await.filter(|map| map.node.is_some()).map(|map| (Instant::now(), map)) };
        first_snapshot(device.take_initial_map_receiver(), accept, query, &mut timing)
            .await
            .map(|(_, map)| map)
    } else {
        tokio::time::timeout(QUERY_TIMEOUT, query).await.ok().flatten()
    };
    let Some(snapshot) = snapshot else { return false };
    let Some(node) = snapshot.node.as_ref() else { return false };
    if state.generation.load(Ordering::SeqCst) != run_id {
        return false;
    }
    let control_node = Some(node_to_summary(node, -1));
    let ipv4 = Some(node.tailnet_address.ipv4.addr().to_string());
    let profile = snapshot.self_profile.as_ref().map(|profile| (
        profile.login_name.clone(),
        profile.display_name.clone().unwrap_or_default(),
        profile.profile_pic_url.clone().unwrap_or_default(),
    ));
    // 只有这次完整响应能推进对端时间。被动流的旧节点只能补充 RTT，不能作为在线状态。
    let peers = match snapshot.peer_update.as_ref() {
        Some(tailscale::PeerUpdate::Full(list)) => {
            let mut latencies = std::collections::HashMap::new();
            // 首次连接不等待探测结果，下次例行刷新再补 RTT。
            if initial_since.is_none()
                && let Ok(Ok(rows)) = tokio::time::timeout(Duration::from_millis(500), device.peers_with_latency()).await
            {
                for (peer, latency) in rows {
                    if let Some(value) = latency {
                        latencies.insert(peer.stable_id.0, value.as_millis().min(i64::MAX as u128) as i64);
                    }
                }
            }
            Some(list.iter().map(|peer| {
                let ms = latencies.get(&peer.stable_id.0).copied().unwrap_or(-1);
                node_to_summary(peer, ms)
            }).collect())
        }
        _ => None,
    };
    if state.generation.load(Ordering::SeqCst) != run_id {
        return false;
    }
    // 和 detach、超时撤销共用临界区，核实后的旧状态不能跨过卸载写回。
    let _guard = lock_unpoison(&state.tun_op_lock);
    if let Some(mount) = expected_mount {
        if state.mount_seq.load(Ordering::SeqCst) != mount || !state.attached.load(Ordering::SeqCst) {
            return false;
        }
    }
    let evidence = RefreshEvidence { control_node, ipv4, profile, peers };
    let mut shared = lock_shared();
    if apply_refresh_evidence(&mut shared, &evidence, now) {
        if initial_since.is_some() && expected_mount.is_some() {
            shared.connect_timing = Some(timing);
        }
        drop(shared);
        publish_status();
        true
    } else {
        false
    }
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

/// Machine identity survives a reinstall; fresh node and network-lock keys still
/// require authorization. Never restore an old node private key from this vault.
fn new_login_identity(machine: Option<machine_identity::MachineKey>) -> Option<KeyFileShape> {
    let mut keys = tailscale::keys::PersistState::default();
    if let Some(machine) = machine {
        if !machine_identity::valid(&machine) { return None; }
        keys.machine_key = tailscale::keys::Export::from_bytes(machine);
    }
    Some(KeyFileShape { key_state: keys })
}

fn remember_machine_identity(data_dir: &str) {
    let result = std::fs::read(keys_file_path(data_dir)).ok()
        .filter(|bytes| validate_identity_bytes(bytes))
        .and_then(|bytes| serde_json::from_slice::<KeyFileShape>(&bytes).ok())
        .map(|keys| machine_identity::remember(keys.key_state.machine_key.as_bytes()));
    // Do not print keys or secret material. Connection remains usable if existing
    // local identity is valid but optional persistent storage is unavailable.
    #[cfg(target_env = "ohos")]
    match result {
        Some(Ok(())) => debug_log(data_dir, "machine identity vault verified"),
        _ => debug_log(data_dir, "machine identity vault unavailable"),
    }
    #[cfg(not(target_env = "ohos"))]
    let _ = result;
}

async fn run_login(run_id: u64, data_dir: String, auth_key: Option<String>, hostname: Option<String>) {
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    cleanup_old_logs(&data_dir);
    let keys_path = keys_file_path(&data_dir);
    // 首次登录在持有身份锁的任务内原子创建，避免取消后仍有异步写留在工作线程。
    match std::fs::read(&keys_path) {
        Ok(bytes) if validate_identity_bytes(&bytes) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            let machine = match machine_identity::load() {
                Ok(value) => value,
                Err(_) => {
                    set_phase_error(run_id, "identity_store|machine identity vault unavailable");
                    return;
                }
            };
            let Some(fresh) = new_login_identity(machine) else {
                set_phase_error(run_id, "identity_store|invalid stored machine identity");
                return;
            };
            if !serde_json::to_vec(&fresh).is_ok_and(|bytes| write_identity_file_atomic(&keys_path, &bytes)) {
                set_phase_error(run_id, "keyfile_write|identity creation failed");
                return;
            }
        }
        _ => {
            set_phase_error(run_id, "keys_invalid|key file invalid");
            return;
        }
    }
    remember_machine_identity(&data_dir);
    let gen_rx = state.gen_watch.subscribe();
    let config = match tokio::select! {
        res = tokio::time::timeout(CONFIG_TIMEOUT, Config::default_with_key_file(&keys_path)) => res,
        _ = wait_generation_change(gen_rx.clone(), run_id) => return,
    } {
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
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    #[cfg(test)]
    if tests::pause_after_config(run_id).await { return; }
    let mut config = config;
    configure_common(&mut config, &data_dir, hostname);

    let registration_start = Instant::now();
    let device = match tokio::select! {
        res = tokio::time::timeout(DEVICE_TIMEOUT, Device::new(&config, auth_key)) => res,
        _ = wait_generation_change(gen_rx, run_id) => return,
    } {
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
    tokio::select! {
        _ = wait_authorized_and_refresh(&device, run_id, &data_dir, registration_start) => {},
        _ = wait_generation_change(state.gen_watch.subscribe(), run_id) => {},
    }
}

/// 等待控制面授权完成并持续刷新状态（登录核心使用）。
async fn wait_authorized_and_refresh(device: &Device, run_id: u64, data_dir: &str, registration_start: Instant) {
    let state = core_state();
    let mut last_url = String::new();
    let auth_deadline = Instant::now() + AUTH_TOTAL_TIMEOUT;
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        if Instant::now() >= auth_deadline {
            set_phase_error(run_id, "timeout|authorization timeout");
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

    let mut confirmed = false;
    for attempt in 0..3 {
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        if refresh_once(device, run_id, None, (attempt == 0).then_some(registration_start)).await {
            confirmed = true;
            break;
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    if !confirmed {
        set_phase_error(run_id, "network|refresh timeout");
        return;
    }
    let mut failures: u32 = 0;
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        tokio::time::sleep(REFRESH_INTERVAL).await;
        if state.generation.load(Ordering::SeqCst) != run_id {
            return;
        }
        if refresh_once(device, run_id, None, None).await {
            failures = 0;
        } else {
            failures += 1;
            if failures >= 3 && state.generation.load(Ordering::SeqCst) == run_id {
                set_phase_error(run_id, "network|refresh timeout");
                return;
            }
        }
    }
}

/// 预热运行时：启动内核（控制面/DERP/路径/隧道会话），空闲态保持离线；收到 TUN fd 后挂载数据面
/// 并重新上线注册，卸载后回到离线预热态以保留会话供快速重连。
/// 控制模块已停止的内核不能再报告“已预热”，否则下次连接要等到超时才会失败。
/// 退回 idle，由扩展在下次连接前重建；已有的错误信息保留。
fn retire_dead_core(state: &CoreState) {
    {
        let _guard = lock_unpoison(&state.tun_op_lock);
        state.warm_alive.store(false, Ordering::SeqCst);
        if let Some(pending) = lock_unpoison(&state.pending_attach).take() {
            let _ = pending.ack.send(false);
        }
        let mut shared = lock_shared();
        if shared.phase == "warm" {
            shared.phase = "idle".to_string();
        }
    }
    publish_status();
}

async fn run_warm(run_id: u64, data_dir: String, hostname: Option<String>) {
    let state = core_state();
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    cleanup_old_logs(&data_dir);
    let keys_path = keys_file_path(&data_dir);
    // 预热只能复用已存在且有效的身份；缺失/损坏时拒绝启动，绝不通过 Config 生成新身份。
    let key_check = match std::fs::read(&keys_path) {
        Ok(bytes) if validate_identity_bytes(&bytes) => Ok(()),
        Ok(_) => Err("keys_invalid|key file invalid"),
        Err(_) => Err("keys_missing|key file missing"),
    };
    if let Err(code) = key_check {
        if state.generation.load(Ordering::SeqCst) == run_id {
            state.warm_alive.store(false, Ordering::SeqCst);
            set_phase_error(run_id, code);
        }
        return;
    }
    remember_machine_identity(&data_dir);
    let gen_rx = state.gen_watch.subscribe();
    let config = match tokio::select! {
        res = tokio::time::timeout(CONFIG_TIMEOUT, Config::default_with_key_file(&keys_path)) => res,
        _ = wait_generation_change(gen_rx.clone(), run_id) => return,
    } {
        Ok(Ok(config)) => config,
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
                set_phase_error(run_id, "keys_timeout|key file timeout");
            }
            return;
        }
    };
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    #[cfg(test)]
    if tests::pause_after_config(run_id).await { return; }
    let mut config = config;
    configure_common(&mut config, &data_dir, hostname);
    #[cfg(test)]
    tests::use_test_control(&mut config);
    // 预热运行时只建立控制面传输连接（TLS/Noise/HTTP2）与 DERP/路径能力，暂不注册上线：
    // 挂载 TUN 后直接复用这条连接注册，避免重连时再做一次完整拨号。
    config.defer_registration = true;

    let (in_tx, in_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(PACKET_CHANNEL_CAPACITY);
    let (out_tx, out_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(PACKET_CHANNEL_CAPACITY);
    if state.generation.load(Ordering::SeqCst) != run_id {
        return;
    }
    *lock_unpoison(&state.warm_in_tx) = Some(in_tx);
    clear_active_tun(state);
    state.attached.store(false, Ordering::SeqCst);
    *lock_unpoison(&state.pending_attach) = None;
    spawn_tun_downlink(out_rx, state.active_tun.clone(), data_dir.clone());
    config.tun_bridge = Some(tailscale::TunBridge {
        packets_in: Arc::new(tokio::sync::Mutex::new(in_rx)),
        packets_out: out_tx,
    });

    let device = match tokio::select! {
        res = tokio::time::timeout(DEVICE_TIMEOUT, Device::new(&config, None)) => res,
        _ = wait_generation_change(gen_rx, run_id) => return,
    } {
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
        shared.session.clear();
        shared.attached = false;
        shared.stale = false;
        shared.updated_at_ms = 0;
    }
    publish_status();
    debug_log(&data_dir, &format!("warm {run_id}: device ready"));

    // 预热（未挂载 TUN）期间不向任何对端投递探测包：关闭开关后不得继续产生用户流量或主动探测。
    let mut authorized = false;
    let mut ever_confirmed = false;
    let mut last_url = String::new();
    let mut attach_started: Option<Instant> = None;
    let mut auth_mount_started: Option<Instant> = None;
    let mut last_live_probe: Option<Instant> = None;
    let mut last_refresh: Option<Instant> = None;
    let mut last_heartbeat = Instant::now();
    let mut refresh_failures: u32 = 0;
    let mut active_mount_seq: u64 = 0;
    let mut online_task: Option<(
        u64,
        tokio::sync::oneshot::Receiver<Result<(), String>>,
        tokio::task::JoinHandle<()>,
    )> = None;
    loop {
        if state.generation.load(Ordering::SeqCst) != run_id {
            // 旧代次只释放自己的异步任务，不得清除新代次的全局通道/挂载/存活标志。
            if let Some((_, _, handle)) = online_task.take() {
                handle.abort();
                let _ = handle.await;
            }
            return;
        }

        // 检查 go_online 异步任务结果：只有仍属于当前挂载代次的结果才能影响状态。
        let mut online_result: Option<(u64, Result<(), String>)> = None;
        if let Some((task_mount, rx, _)) = online_task.as_mut() {
            match rx.try_recv() {
                Ok(res) => online_result = Some((*task_mount, res)),
                Err(tokio::sync::oneshot::error::TryRecvError::Empty) => {}
                Err(tokio::sync::oneshot::error::TryRecvError::Closed) => {
                    online_result = Some((*task_mount, Err("online task closed".to_string())));
                }
            }
        }
        if online_result.is_some() {
            online_task = None;
        }
        if let Some((task_mount, res)) = online_result {
            let current_mount = task_mount == active_mount_seq
                && state.mount_seq.load(Ordering::SeqCst) == task_mount
                && state.attached.load(Ordering::SeqCst);
            if current_mount {
                match res {
                    Ok(()) => {}
                    Err(err) => {
                        if !ever_confirmed {
                            if state.generation.load(Ordering::SeqCst) == run_id {
                                set_phase_error(run_id, &format!("network|go_online {err}"));
                            }
                            authorized = false;
                        } else if state.generation.load(Ordering::SeqCst) == run_id {
                            let mut shared = lock_shared();
                            if shared.phase == "authorized" && !shared.stale {
                                shared.stale = true;
                                drop(shared);
                                publish_status();
                            }
                        }
                    }
                }
            }
        }

        // 卸载请求先于新挂载处理：快速重挂时保留 detach 的 go_offline，不把旧挂载遗留为在线。
        if state.detach_requested.swap(false, Ordering::SeqCst) {
            {
                let _guard = lock_unpoison(&state.tun_op_lock);
                stop_current_pump(state);
                join_uplink(state);
                clear_active_tun(state);
                state.attached.store(false, Ordering::SeqCst);
            }
            // 先取消并等待旧挂载的 go_online，避免迟到上线覆盖即将执行的 go_offline。
            if let Some((_, _, handle)) = online_task.take() {
                handle.abort();
                let _ = handle.await;
            }
            active_mount_seq = 0;
            authorized = false;
            ever_confirmed = false;
            last_url.clear();
            attach_started = None;
            auth_mount_started = None;
            last_live_probe = None;
            refresh_failures = 0;
            last_refresh = None;
            // 上线和离线命令在上游同一 actor 内串行执行。离线确认不能耗尽下一次挂载的 ACK 期限。
            let off_res = tokio::time::timeout(Duration::from_secs(1), device.go_offline()).await;
            debug_log(&data_dir, &format!("warm {run_id}: detached tun, go_offline={off_res:?}"));
            if state.generation.load(Ordering::SeqCst) != run_id {
                return;
            }
            // 超时只说明控制模块在忙；返回错误才说明它已停止，这个内核再也上不了线。
            if matches!(off_res, Ok(Err(_))) {
                retire_dead_core(state);
                return;
            }
        }

        // 挂载 TUN：取出请求后先在锁外等待旧上线任务结束，再在锁内复核挂载代次后安装。
        let pending = {
            let _guard = lock_unpoison(&state.tun_op_lock);
            lock_unpoison(&state.pending_attach).take()
        };
        if let Some(attach) = pending {
            let PendingAttach {
                seq: _seq,
                mount_seq: attach_mount,
                session: attach_session,
                uplink_fd,
                downlink_fd,
                ack,
            } = attach;
            let mut ack = Some(ack);
            if state.generation.load(Ordering::SeqCst) != run_id
                || state.mount_seq.load(Ordering::SeqCst) != attach_mount
            {
            } else {
                if let Some((_, _, handle)) = online_task.take() {
                    handle.abort();
                    let _ = handle.await;
                }
                let mut installed = false;
                {
                    let _guard = lock_unpoison(&state.tun_op_lock);
                    if state.generation.load(Ordering::SeqCst) == run_id
                        && state.mount_seq.load(Ordering::SeqCst) == attach_mount
                    {
                        let tx = lock_unpoison(&state.warm_in_tx).clone();
                        if let Some(tx) = tx {
                            stop_current_pump(state);
                            join_uplink(state);
                            let stop = Arc::new(AtomicBool::new(false));
                            *lock_unpoison(&state.pump_stop) = Some(stop.clone());
                            let uplink = spawn_tun_uplink(uplink_fd, tx, stop, data_dir.clone());
                            *lock_unpoison(&state.uplink_thread) = Some(uplink);
                            *lock_unpoison(&state.active_tun) = Some(downlink_fd);
                            state.attached.store(true, Ordering::SeqCst);
                            authorized = false;
                            ever_confirmed = false;
                            last_url.clear();
                            attach_started = Some(Instant::now());
                            auth_mount_started = None;
                            refresh_failures = 0;
                            last_refresh = None;
                            last_live_probe = None;
                            {
                                let mut shared = lock_shared();
                                shared.connect_timing = None;
                                shared.phase = "connecting".to_string();
                                shared.session = attach_session.clone();
                                shared.attached = true;
                                shared.cached = false;
                                shared.stale = false;
                                shared.updated_at_ms = 0;
                                shared.peers_synced_at_ms = 0;
                                shared.auth_url.clear();
                                shared.error.clear();
                            }
                            publish_status();
                            // 缓存预载仅用于重连瞬间占位展示，不能作为本次连接成功依据。
                            preload_cached_status(&data_dir, &attach_session);
                            active_mount_seq = attach_mount;
                            let (otx, orx) = tokio::sync::oneshot::channel();
                            let online_device = device.clone();
                            let handle = tokio::spawn(async move {
                                let res = match tokio::time::timeout(Duration::from_secs(8), online_device.go_online()).await {
                                    Ok(Ok(())) => Ok(()),
                                    Ok(Err(e)) => Err(format!("{e}")),
                                    Err(_) => Err("timeout".to_string()),
                                };
                                let _ = otx.send(res);
                            });
                            online_task = Some((attach_mount, orx, handle));
                            debug_log(&data_dir, &format!("warm {run_id}: attached tun"));
                            installed = true;
                            if let Some(done) = ack.take() {
                                let _ = done.send(true);
                            }
                        }
                    }
                }
                if !installed {
                    if let Some(done) = ack.take() {
                        let _ = done.send(false);
                    }
                }
            }
        }

        let attached = state.attached.load(Ordering::SeqCst)
            && active_mount_seq != 0
            && state.mount_seq.load(Ordering::SeqCst) == active_mount_seq;
        // 已挂载期间周期发布心跳（约 2 秒一次），让扩展/UI 能区分核心循环仍存活与控制面同步是否新鲜。
        if attached && last_heartbeat.elapsed() >= Duration::from_secs(2) {
            last_heartbeat = Instant::now();
            publish_status();
        }

        if attached && !authorized {
            match tokio::time::timeout(Duration::from_millis(600), device.is_authorized()).await {
                Ok(Ok(AuthState::Authorized)) => {
                    authorized = true;
                    last_refresh = None;
                    auth_mount_started = None;
                    debug_log(&data_dir, &format!("warm {run_id}: authorized (online)"));
                }
                Ok(Ok(AuthState::NotAuthorized(url))) => {
                    let url_text = url.to_string();
                    if auth_mount_started.is_none() {
                        auth_mount_started = Some(Instant::now());
                    }
                    let expired = auth_mount_started
                        .map(|t| t.elapsed() >= ATTACH_AUTH_TIMEOUT)
                        .unwrap_or(false);
                    if expired {
                        if state.generation.load(Ordering::SeqCst) == run_id {
                            set_phase_error(run_id, "timeout|authorization timeout");
                        }
                        authorized = false;
                    } else if url_text != last_url {
                        last_url = url_text.clone();
                        set_authorizing(run_id, &url_text);
                    }
                }
                Ok(Err(err)) => {
                    let settling = attach_started
                        .map(|t| t.elapsed() < Duration::from_secs(6))
                        .unwrap_or(false);
                    if !settling {
                        if state.generation.load(Ordering::SeqCst) == run_id {
                            set_phase_error(run_id, &error_text(&err));
                        }
                        authorized = false;
                    }
                }
                Err(_) => {}
            }
            if state.generation.load(Ordering::SeqCst) != run_id {
                if let Some((_, _, handle)) = online_task.take() {
                    handle.abort();
                    let _ = handle.await;
                }
                return;
            }
            if state.mount_seq.load(Ordering::SeqCst) != active_mount_seq
                || !state.attached.load(Ordering::SeqCst)
            {
                continue;
            }
        }

        if attached && authorized {
            let forced = state.force_refresh.swap(false, Ordering::SeqCst);
            if forced {
                last_live_probe = None;
            }
            let due = refresh_due(last_refresh.map(|t| t.elapsed()), ever_confirmed, forced);
            if due {
                let refresh_mount = active_mount_seq;
                let initial_since = attach_started.filter(|_| !forced && !ever_confirmed && last_refresh.is_none());
                // 挂载已撤销时不让慢控制面查询挡住下一次挂载。忽略本次挂载留下的通知。
                let confirmed = tokio::select! {
                    result = refresh_once(&device, run_id, Some(refresh_mount), initial_since) => result,
                    _ = wait_generation_change(state.gen_watch.subscribe(), run_id) => false,
                    _ = async {
                        while state.mount_seq.load(Ordering::SeqCst) == refresh_mount {
                            state.attach_notify.notified().await;
                        }
                    } => false,
                };
                if state.generation.load(Ordering::SeqCst) != run_id {
                    if let Some((_, _, handle)) = online_task.take() {
                        handle.abort();
                        let _ = handle.await;
                    }
                    return;
                }
                // refresh 等待期间可能已经 detach 或重挂：旧结果不得影响新挂载会话。
                if active_mount_seq == 0
                    || active_mount_seq != refresh_mount
                    || state.mount_seq.load(Ordering::SeqCst) != refresh_mount
                    || !state.attached.load(Ordering::SeqCst)
                {
                    continue;
                }
                last_refresh = Some(Instant::now());
                if confirmed {
                    refresh_failures = 0;
                    ever_confirmed = true;
                } else {
                    refresh_failures += 1;
                    // 复用旧登记上线后，控制面仍可能要求重新登录：回到授权流程，不当作网络错误。
                    let login_required = !ever_confirmed && matches!(
                        tokio::time::timeout(Duration::from_millis(100), device.is_authorized()).await,
                        Ok(Ok(AuthState::NotAuthorized(_)))
                    );
                    if login_required {
                        authorized = false;
                        refresh_failures = 0;
                    } else if refresh_failures >= 3 {
                        refresh_failures = 0;
                        if ever_confirmed {
                            // 短时控制面不可达：保留仍可用的本机数据通道，只标记状态陈旧。
                            let mut shared = lock_shared();
                            if shared.phase == "authorized" && !shared.stale {
                                shared.stale = true;
                                drop(shared);
                                publish_status();
                            }
                        } else if state.generation.load(Ordering::SeqCst) == run_id {
                            set_phase_error(run_id, "network|refresh timeout");
                            authorized = false;
                        }
                    }
                }
            }
            // 投递探测前再次复查挂载代次与存活，确保晚到任务不会向新会话注入流量。
            if state.generation.load(Ordering::SeqCst) != run_id {
                if let Some((_, _, handle)) = online_task.take() {
                    handle.abort();
                    let _ = handle.await;
                }
                return;
            }
            if active_mount_seq == 0
                || state.mount_seq.load(Ordering::SeqCst) != active_mount_seq
                || !state.attached.load(Ordering::SeqCst)
            {
                continue;
            }
            // 仅在已连接且已确认授权时按需、有上限地采样在线对端 RTT。
            let live_due = last_live_probe
                .map(|t| t.elapsed() >= PROBE_INTERVAL)
                .unwrap_or(true);
            if ever_confirmed && live_due {
                let probe_mount = active_mount_seq;
                let (src, targets) = {
                    let shared = lock_shared();
                    let src = shared.ipv4.parse::<Ipv4Addr>().ok();
                    let targets = shared
                        .peers
                        .iter()
                        .filter(|peer| peer.status == "online")
                        .filter_map(|peer| peer.ipv4.parse::<Ipv4Addr>().ok())
                        .take(PROBE_MAX_TARGETS)
                        .collect::<Vec<_>>();
                    (src, targets)
                };
                if state.generation.load(Ordering::SeqCst) == run_id
                    && active_mount_seq == probe_mount
                    && state.mount_seq.load(Ordering::SeqCst) == probe_mount
                    && state.attached.load(Ordering::SeqCst)
                {
                    if let (Some(src), Some(tx)) = (src, lock_unpoison(&state.warm_in_tx).clone()) {
                        for dst in &targets {
                            if *dst != src
                                && state.generation.load(Ordering::SeqCst) == run_id
                                && state.mount_seq.load(Ordering::SeqCst) == probe_mount
                                && state.attached.load(Ordering::SeqCst)
                            {
                                let _ = tx.try_send(build_warm_probe(src, *dst));
                            }
                        }
                    }
                    last_live_probe = Some(Instant::now());
                }
            }
        }

        let _ = tokio::time::timeout(Duration::from_millis(200), state.attach_notify.notified()).await;
    }
}

/// 停止上一代内核并确认结果。wait=true 时最多等待 7 秒且返回是否已确认关闭；
/// 关闭任务仍在进行时，后续调用会等待同一任务，不能因为 device 已被 take 就误判为已停稳。
fn shutdown_previous_device(state: &'static CoreState, wait: bool) -> bool {
    let mut slot = lock_unpoison(&state.shutdown);
    if !slot.in_progress {
        if let Some(device) = lock_device().take() {
            slot.in_progress = true;
            slot.last_ok = false;
            let log_dir = lock_unpoison(&state.data_dir).clone();
            state.runtime.spawn(async move {
                debug_log(&log_dir, "stop: graceful shutdown begin");
                let result = tokio::time::timeout(
                    Duration::from_secs(5),
                    device.force_shutdown(Some(Duration::from_secs(4))),
                )
                .await;
                let ok = matches!(result, Ok(tailscale::ShutdownStatus::Success));
                debug_log(&log_dir, &format!("stop: graceful shutdown done ok={ok}"));
                let state = core_state();
                let mut finished = lock_unpoison(&state.shutdown);
                // 关闭失败后保留设备，后续 stop 必须重新确认，不能永远复用一次失败的结果。
                if !ok {
                    *lock_device() = Some(device);
                }
                finished.in_progress = false;
                finished.last_ok = ok;
                state.shutdown_cv.notify_all();
            });
        }
    }
    if !wait {
        return true;
    }
    let deadline = Instant::now() + Duration::from_secs(7);
    while slot.in_progress {
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        let (guard, timeout) = state
            .shutdown_cv
            .wait_timeout(slot, deadline.saturating_duration_since(now))
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        slot = guard;
        if timeout.timed_out() && slot.in_progress {
            return false;
        }
    }
    slot.last_ok
}

fn reset_tun_state(state: &'static CoreState) {
    {
        let _guard = lock_unpoison(&state.tun_op_lock);
        state.mount_seq.fetch_add(1, Ordering::SeqCst);
        stop_current_pump(state);
        join_uplink(state);
        clear_warm_channels(state);
        clear_active_tun(state);
        state.attached.store(false, Ordering::SeqCst);
        state.detach_requested.store(false, Ordering::SeqCst);
        state.warm_alive.store(false, Ordering::SeqCst);
        state.force_refresh.store(false, Ordering::SeqCst);
    }
    // 清除活动会话，避免旧挂载标识残留在新状态中。
    let mut shared = lock_shared();
    shared.session.clear();
    shared.attached = false;
    shared.stale = false;
    shared.updated_at_ms = 0;
}

fn publish_startup_error(code: &str) {
    *lock_shared() = CoreStatus {
        phase: "error".to_string(),
        error: code.to_string(),
        ..Default::default()
    };
    publish_status();
}

// 两个进程锁定同一个私有目录 inode。描述符保留到任务与 Device 都已确认退出。
fn exclusive_identity(dir: &str) -> Option<std::fs::File> {
    let directory = std::fs::File::open(dir).ok()?;
    directory.try_lock().ok()?;
    Some(directory)
}

fn cleanup_path(dir: &str) -> String {
    format!("{dir}/logout.pending")
}

fn begin_identity_use(state: &CoreState, dir: &str) -> bool {
    let mut lease = lock_unpoison(&state.identity_lease);
    lease.take();
    let Some(file) = exclusive_identity(dir) else { return false };
    if std::path::Path::new(&cleanup_path(dir)).try_exists().unwrap_or(true) {
        return false;
    }
    *lease = Some(file);
    true
}

fn start_warm_inner(data_dir: String, hostname: Option<String>) {
    let state = core_state();
    let _identity = lock_identity();
    let _life = lock_unpoison(&state.lifecycle);
    let run_id = bump_generation(state);
    if !wait_tasks(state, Duration::from_secs(12)) {
        publish_startup_error("shutdown|previous task not stopped");
        return;
    }
    reset_tun_state(state);
    *lock_unpoison(&state.data_dir) = data_dir.clone();
    if !shutdown_previous_device(state, true) {
        publish_startup_error("shutdown|previous device not stopped");
        return;
    }
    if !begin_identity_use(state, &data_dir) {
        *lock_shared() = CoreStatus { phase: "error".into(), error: "identity_busy|identity unavailable".into(), ..Default::default() };
        return;
    }
    if !recover_identity_files(&data_dir) {
        publish_startup_error("identity_recovery|rollback recovery failed");
        lock_unpoison(&state.identity_lease).take();
        return;
    }
    // 启动前校验身份文件存在且有效；预热绝不能在缺失身份时生成新身份。
    match std::fs::read(keys_file_path(&data_dir)) {
        Ok(bytes) if validate_identity_bytes(&bytes) => {}
        Ok(_) => {
            publish_startup_error("keys_invalid|key file invalid");
            lock_unpoison(&state.identity_lease).take();
            return;
        }
        Err(_) => {
            publish_startup_error("keys_missing|key file missing");
            lock_unpoison(&state.identity_lease).take();
            return;
        }
    }
    *lock_shared() = CoreStatus { phase: "starting".to_string(), ..Default::default() };
    publish_status();
    spawn_tracked(state, run_warm(run_id, data_dir, hostname));
}

fn start_login_inner(data_dir: String, auth_key: Option<String>, hostname: Option<String>) {
    let state = core_state();
    let _identity = lock_identity();
    let _life = lock_unpoison(&state.lifecycle);
    let run_id = bump_generation(state);
    if !wait_tasks(state, Duration::from_secs(12)) {
        publish_startup_error("shutdown|previous task not stopped");
        return;
    }
    reset_tun_state(state);
    *lock_unpoison(&state.data_dir) = data_dir.clone();
    if !shutdown_previous_device(state, true) {
        publish_startup_error("shutdown|previous device not stopped");
        return;
    }
    if !begin_identity_use(state, &data_dir) {
        *lock_shared() = CoreStatus { phase: "error".into(), error: "identity_busy|identity unavailable".into(), ..Default::default() };
        return;
    }
    if !recover_identity_files(&data_dir) {
        publish_startup_error("identity_recovery|rollback recovery failed");
        lock_unpoison(&state.identity_lease).take();
        return;
    }
    *lock_shared() = CoreStatus { phase: "starting".to_string(), ..Default::default() };
    publish_status();
    spawn_tracked(state, run_login(run_id, data_dir, auth_key, hostname));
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
    key.starts_with("tskey-auth-") && key.len() > "tskey-auth-".len()
        && key.len() <= MAX_AUTH_KEY_LEN && key.bytes().all(|c| c.is_ascii_graphic())
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_core_version() -> *const c_char {
    c"0.1.3-tailscale-rs-0.8.0".as_ptr()
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_login_start(data_dir: *const c_char, auth_key: *const c_char, hostname: *const c_char) {
    ffi_guard((), || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return;
        };
        let hostname = cstr_to_string_limited(hostname, MAX_HOSTNAME_LEN);
        // 只有显式空值代表浏览器登录，读取失败或超限的密钥不能走交互式登录。
        let key_text = cstr_to_string_limited(auth_key, MAX_AUTH_KEY_LEN);
        let auth_key = if auth_key.is_null() || key_text.as_deref() == Some("") {
            None
        } else {
            let trimmed = key_text.as_deref().unwrap_or_default().trim();
            if !valid_auth_key(trimmed) {
                let _identity = lock_identity();
                let stopped = stop_inner(true);
                *lock_shared() = CoreStatus {
                    phase: "error".to_string(),
                    error: if stopped { "authkey_rejected|invalid auth key format" }
                           else { "shutdown|previous task not stopped" }.into(),
                    ..Default::default()
                };
                return;
            }
            Some(trimmed.to_string())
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

fn valid_session_id(session: &str) -> bool {
    !session.is_empty()
        && session.len() <= MAX_SESSION_LEN
        && session
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
}

/// 把 TUN fd 复制为自有副本并挂载到预热中的内核；等待预热运行时就绪且确认消费后返回 1。
/// 调用方在调用返回后仍拥有并负责关闭自己的 fd。session 标识本次挂载操作，写入状态并用于确认归属。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_attach_tun(tun_fd: i32, session: *const c_char) -> i32 {
    ffi_guard(0, || {
        if tun_fd < 0 {
            return 0;
        }
        let Some(session_text) = cstr_to_string_limited(session, MAX_SESSION_LEN) else {
            return 0;
        };
        if !valid_session_id(&session_text) {
            return 0;
        }
        let state = core_state();
        let run_id = state.generation.load(Ordering::SeqCst);
        if run_id == 0 {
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
            if Instant::now() >= deadline || state.generation.load(Ordering::SeqCst) != run_id {
                return 0;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        if state.generation.load(Ordering::SeqCst) != run_id {
            return 0;
        }
        static ATTACH_SEQ: AtomicU64 = AtomicU64::new(0);
        let seq = ATTACH_SEQ.fetch_add(1, Ordering::SeqCst) + 1;
        let mount_seq;
        let (tx, rx) = std::sync::mpsc::sync_channel::<bool>(1);
        {
            let _guard = lock_unpoison(&state.tun_op_lock);
            if state.generation.load(Ordering::SeqCst) != run_id || !state.warm_alive.load(Ordering::SeqCst) {
                return 0;
            }
            mount_seq = state.mount_seq.fetch_add(1, Ordering::SeqCst) + 1;
            *lock_unpoison(&state.pending_attach) = Some(PendingAttach {
                seq,
                mount_seq,
                session: session_text.clone(),
                uplink_fd,
                downlink_fd,
                ack: tx,
            });
            // 不在此清除尚未处理的 detach_requested：快速重挂时旧挂载仍须完成 go_offline。
        }
        state.attach_notify.notify_one();
        match rx.recv_timeout(ATTACH_ACK_TIMEOUT) {
            Ok(true) => 1,
            _ => {
                // 超时：要么请求尚未被取走（丢弃），要么已被取走并挂载（立即回收本次挂载），
                // 绝不允许返回 0 后仍留下活动 fd 或后续把旧请求挂上。
                let _guard = lock_unpoison(&state.tun_op_lock);
                // 消费者可能已取走但尚未安装。只撤回自己的代次，不使后续挂载失效。
                if state.mount_seq.compare_exchange(mount_seq, mount_seq.wrapping_add(1),
                    Ordering::SeqCst, Ordering::SeqCst).is_err() {
                    return 0;
                }
                let pending = lock_unpoison(&state.pending_attach).take();
                if let Some(p) = pending {
                    if p.seq == seq {
                        let _ = p.ack.send(false);
                    } else {
                        *lock_unpoison(&state.pending_attach) = Some(p);
                    }
                } else {
                    let is_mine = {
                        let shared = lock_shared();
                        shared.session == session_text
                    };
                    if is_mine && state.attached.swap(false, Ordering::SeqCst) {
                        state.detach_requested.store(true, Ordering::SeqCst);
                        stop_current_pump(state);
                        join_uplink(state);
                        clear_active_tun(state);
                        {
                            let mut shared = lock_shared();
                            shared.session.clear();
                            shared.attached = false;
                            shared.phase = if state.warm_alive.load(Ordering::SeqCst) {
                                "warm".to_string()
                            } else {
                                "idle".to_string()
                            };
                            shared.stale = false;
                            shared.updated_at_ms = 0;
                            shared.cached = false;
                            shared.auth_url.clear();
                            shared.error.clear();
                        }
                        publish_status();
                        state.attach_notify.notify_one();
                    }
                }
                0
            }
        }
    })
}

/// 卸载 TUN：停止并等待上行读取线程退出、关闭自有下行 fd；保留内核与隧道会话供快速重连。
/// 同步确认已卸载并发布本次断开状态，不依赖后台循环何时处理请求。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_detach_tun() -> i32 {
    ffi_guard(0, || {
        let state = core_state();
        {
            let _guard = lock_unpoison(&state.tun_op_lock);
            state.mount_seq.fetch_add(1, Ordering::SeqCst);
            state.detach_requested.store(true, Ordering::SeqCst);
            stop_current_pump(state);
            join_uplink(state);
            clear_active_tun(state);
            if let Some(pending) = lock_unpoison(&state.pending_attach).take() {
                let _ = pending.ack.send(false);
            }
            state.attached.store(false, Ordering::SeqCst);
            let warm_alive = state.warm_alive.load(Ordering::SeqCst);
            let mut shared = lock_shared();
            shared.session.clear();
            shared.attached = false;
            shared.stale = false;
            shared.updated_at_ms = 0;
            shared.cached = false;
            shared.auth_url.clear();
            if shared.phase == "authorized" || shared.phase == "connecting" || shared.phase == "authorizing" {
                shared.phase = if warm_alive { "warm".to_string() } else { "idle".to_string() };
                shared.error.clear();
            }
        }
        state.attach_notify.notify_one();
        publish_status();
        1
    })
}

/// 严格校验节点身份文件：复用上游 PersistState 的反序列化格式，拒绝缺失、空字段、错误类型与超限内容。
/// 同时要求三把私钥均存在且不是全零，不允许把新生成/空壳身份当作有效备份。
fn validate_identity_bytes(bytes: &[u8]) -> bool {
    if bytes.is_empty() || bytes.len() > 1024 * 1024 {
        return false;
    }
    let parsed: KeyFileShape = match serde_json::from_slice(bytes) {
        Ok(value) => value,
        Err(_) => return false,
    };
    let keys = [
        parsed.key_state.machine_key.as_bytes(),
        parsed.key_state.network_lock_key.as_bytes(),
        parsed.key_state.node_key.as_bytes(),
    ];
    keys.iter().all(|key| key.iter().any(|b| *b != 0))
}

fn identity_backup_path(data_dir: &str) -> String {
    format!("{}/{}", data_dir.trim_end_matches('/'), BACKUP_FILE_NAME)
}

fn identity_rollback_path(data_dir: &str) -> String {
    format!("{}/identity_rollback.json", data_dir.trim_end_matches('/'))
}

/// 身份备份/恢复/退出与登录启动共用互斥，避免并发改写密钥文件。
static IDENTITY_LOCK: Mutex<()> = Mutex::new(());

fn lock_identity() -> MutexGuard<'static, ()> {
    IDENTITY_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn remove_checked(path: &str) -> bool {
    match std::fs::remove_file(path) {
        Ok(()) => !std::path::Path::new(path).exists(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => true,
        Err(_) => false,
    }
}

fn remove_matching_files(dir: &str, prefixes: &[&str], suffix: &str) -> bool {
    let mut ok = true;
    let Ok(entries) = std::fs::read_dir(dir) else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name.ends_with(suffix) && prefixes.iter().any(|prefix| name.starts_with(prefix)) {
            let path = entry.path();
            match std::fs::remove_file(&path) {
                Ok(()) => {}
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                Err(_) => ok = false,
            }
        }
    }
    ok
}

/// 写身份文件到同目录临时文件（0600 + fsync + 严格重读校验）后原子替换目标。
fn write_identity_file_atomic(path: &str, bytes: &[u8]) -> bool {
    use std::io::Write;
    if !validate_identity_bytes(bytes) {
        return false;
    }
    static ID_SEQ: AtomicU64 = AtomicU64::new(0);
    let seq = ID_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = format!("{path}.{}.{seq}.tmp", std::process::id());
    let ok;
    let write_result = (|| -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        // 重读临时副本，确认写入完整且格式仍被严格校验接受。
        let readback = std::fs::read(&tmp)?;
        if readback != bytes || !validate_identity_bytes(&readback) {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "verify failed"));
        }
        std::fs::rename(&tmp, path)?;
        sync_parent_dir(path);
        Ok(())
    })();
    if write_result.is_ok() {
        ok = true;
    } else {
        let _ = std::fs::remove_file(&tmp);
        ok = false;
    }
    ok
}

/// 恢复中途退出后的兜底：若存在回滚副本，优先保留当前有效密钥；当前缺失/无效时用有效回滚副本恢复。
/// 返回是否已得到确定结果；无法确认（保留现场、副本无法恢复）时返回 false 以阻止继续启动。
fn recover_identity_files(data_dir: &str) -> bool {
    let rollback = identity_rollback_path(data_dir);
    if !std::path::Path::new(&rollback).exists() {
        return true;
    }
    let keys = keys_file_path(data_dir);
    let current_valid = std::fs::read(&keys)
        .map(|bytes| validate_identity_bytes(&bytes))
        .unwrap_or(false);
    if current_valid {
        let removed = remove_checked(&rollback);
        if removed {
            sync_parent_dir(&keys);
        }
        return removed;
    }
    let rollback_valid = std::fs::read(&rollback)
        .map(|bytes| validate_identity_bytes(&bytes))
        .unwrap_or(false);
    if !rollback_valid {
        // 当前密钥缺失/无效且回滚副本也不可用：保留回滚文件并阻止启动，不能静默生成新身份。
        return false;
    }
    let moved = std::fs::rename(&rollback, &keys).is_ok();
    if !moved {
        let Ok(bytes) = std::fs::read(&rollback) else {
            return false;
        };
        if !write_identity_file_atomic(&keys, &bytes) {
            return false;
        }
        if !remove_checked(&rollback) {
            return false;
        }
    }
    let _ = std::fs::set_permissions(&keys, std::fs::Permissions::from_mode(0o600));
    sync_parent_dir(&keys);
    std::fs::read(&keys)
        .map(|bytes| validate_identity_bytes(&bytes))
        .unwrap_or(false)
        && !std::path::Path::new(&rollback).exists()
}

#[cfg(test)]
mod failpoints {
    use std::sync::atomic::{AtomicU8, Ordering};
    const READBACK_FAIL: u8 = 1;
    const ROLLBACK_WRITE_FAIL: u8 = 2;
    const ROLLBACK_FALLBACK_FAIL: u8 = 4;
    static FLAGS: AtomicU8 = AtomicU8::new(0);
    pub const FLAG_READBACK: u8 = READBACK_FAIL;
    pub const FLAG_ROLLBACK_WRITE: u8 = ROLLBACK_WRITE_FAIL;
    pub const FLAG_ROLLBACK_FALLBACK: u8 = ROLLBACK_FALLBACK_FAIL;
    pub fn set(flags: u8) {
        FLAGS.store(flags, Ordering::SeqCst);
    }
    pub fn clear() {
        FLAGS.store(0, Ordering::SeqCst);
    }
    pub fn readback_fails() -> bool {
        FLAGS.load(Ordering::SeqCst) & READBACK_FAIL != 0
    }
    pub fn rollback_write_fails() -> bool {
        FLAGS.load(Ordering::SeqCst) & ROLLBACK_WRITE_FAIL != 0
    }
    pub fn rollback_fallback_fails() -> bool {
        FLAGS.load(Ordering::SeqCst) & ROLLBACK_FALLBACK_FAIL != 0
    }
}

fn restore_readback_matches(dst: &str, bytes: &[u8]) -> bool {
    #[cfg(test)]
    {
        if failpoints::readback_fails() {
            return false;
        }
    }
    let readback = std::fs::read(dst).unwrap_or_default();
    readback == bytes && validate_identity_bytes(&readback)
}

/// 用回滚副本恢复原文件并核实恢复结果；原子写失败时尝试直接写回，两者都失败返回 false。
fn restore_identity_rollback_verified(dst: &str, rollback: &str) -> bool {
    let Ok(old_bytes) = std::fs::read(rollback) else {
        return false;
    };
    let wrote;
    #[cfg(test)]
    {
        if failpoints::rollback_write_fails() {
            wrote = false;
        } else {
            wrote = write_identity_file_atomic(dst, &old_bytes);
        }
    }
    #[cfg(not(test))]
    {
        wrote = write_identity_file_atomic(dst, &old_bytes);
    }
    if !wrote {
        #[cfg(test)]
        if failpoints::rollback_fallback_fails() {
            return false;
        }
        if std::fs::write(dst, &old_bytes).is_err() {
            return false;
        }
    }
    let _ = std::fs::set_permissions(dst, std::fs::Permissions::from_mode(0o600));
    sync_parent_dir(dst);
    std::fs::read(dst).map(|data| data == old_bytes).unwrap_or(false)
}

/// 只返回与当前身份匹配的缓存元数据。缺文件时不生成身份。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_identity_status(data_dir: *const c_char) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return std::ptr::null_mut();
        };
        let mut status = CoreStatus::default();
        status.phase = if std::path::Path::new(&cleanup_path(&dir)).try_exists().unwrap_or(true) {
            "cleanup"
        } else if std::fs::read(keys_file_path(&dir)).is_ok_and(|b| validate_identity_bytes(&b)) {
            if let Some(cache) = read_cached_status(&dir) {
                status.profile_verified = cache.profile_verified;
                status.login_name = cache.login_name;
                status.tailnet = cache.tailnet;
                status.self_node = cache.self_node;
                status.ipv4 = cache.ipv4;
            }
            "valid"
        } else if std::path::Path::new(&identity_rollback_path(&dir)).exists() {
            "recovery"
        } else {
            "missing"
        }.into();
        c_string(&serde_json::to_string(&status).unwrap_or_default())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn ymesh_backup_identity(data_dir: *const c_char) -> i32 {
    ffi_guard(0, || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return 0;
        };
        let _guard = lock_identity();
        // 在线备份只读当前身份，不能与另一个进程争用回滚文件。
        if std::path::Path::new(&cleanup_path(&data_dir)).try_exists().unwrap_or(true)
            || std::path::Path::new(&identity_rollback_path(&data_dir)).try_exists().unwrap_or(true)
        {
            return 0;
        }
        let src = keys_file_path(&data_dir);
        let dst = identity_backup_path(&data_dir);
        match std::fs::read(&src) {
            Ok(bytes) if validate_identity_bytes(&bytes) => {
                if write_identity_file_atomic(&dst, &bytes) {
                    1
                } else {
                    0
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
        let _guard = lock_identity();
        // 先确认内核（本进程）已停稳；未确认时不触碰任何身份文件。
        if !stop_inner(true) {
            return 0;
        }
        let Some(_lease) = exclusive_identity(&data_dir) else { return 0 };
        if std::path::Path::new(&cleanup_path(&data_dir)).exists() { return 0; }
        restore_identity_locked(&data_dir)
    })
}

fn restore_identity_locked(data_dir: &str) -> i32 {
    if !recover_identity_files(data_dir) {
        return 0;
    }
    let src = identity_backup_path(data_dir);
    let bytes = match std::fs::read(&src) {
        Ok(bytes) if validate_identity_bytes(&bytes) => bytes,
        _ => return 0,
    };
    let dst = keys_file_path(data_dir);
    // 旧身份保留为同目录回滚副本，直到新文件通过本地严格重读。
    let rollback = identity_rollback_path(data_dir);
    let had_old = std::path::Path::new(&dst).exists();
    if had_old {
        match std::fs::read(&dst) {
            Ok(old_bytes) if validate_identity_bytes(&old_bytes) => {
                if !write_identity_file_atomic(&rollback, &old_bytes) {
                    return 0;
                }
            }
            _ => {
                // 旧文件本身不可读/损坏：保留原始字节副本，失败时可回滚到原样。
                match std::fs::read(&dst) {
                    Ok(old_bytes) => {
                        use std::io::Write;
                        let mut ok = false;
                        if let Ok(mut f) = std::fs::OpenOptions::new()
                            .create(true)
                            .truncate(true)
                            .write(true)
                            .mode(0o600)
                            .open(&rollback)
                        {
                            if f.write_all(&old_bytes).is_ok() && f.sync_all().is_ok() {
                                ok = true;
                            }
                        }
                        if !ok {
                            let _ = std::fs::remove_file(&rollback);
                            return 0;
                        }
                    }
                    Err(_) => return 0,
                }
            }
        }
    }
    if !write_identity_file_atomic(&dst, &bytes) {
        // 写入失败不会替换目标：核实目标仍为原字节后再清理 rollback，无法确认则保留。
        if had_old {
            let intact = std::fs::read(&dst)
                .ok()
                .zip(std::fs::read(&rollback).ok())
                .map(|(cur, old)| cur == old)
                .unwrap_or(false);
            if intact || restore_identity_rollback_verified(&dst, &rollback) {
                let _ = remove_checked(&rollback);
            }
        }
        return 0;
    }
    if !restore_readback_matches(&dst, &bytes) {
        // 替换后重读失败：用保留的旧副本恢复原文件并核实结果。
        if had_old {
            if restore_identity_rollback_verified(&dst, &rollback) {
                let _ = remove_checked(&rollback);
                sync_parent_dir(&dst);
            } else {
                // 回滚原子写与兜底写均失败：不得删除最后可用副本 rollback；
                // 尽量移除未通过校验的新文件，后续启动由有效回滚副本恢复。
                if remove_checked(&dst) {
                    sync_parent_dir(&dst);
                }
            }
        } else {
            let _ = remove_checked(&dst);
            let _ = remove_checked(&rollback);
        }
        return 0;
    }
    let _ = remove_checked(&rollback);
    sync_parent_dir(&dst);
    // 身份变化后旧状态/netmap 缓存不再适用（保留备份本身以便重复恢复）。
    remove_status_and_netmap_caches(data_dir);
    {
        let mut shared = lock_shared();
        *shared = CoreStatus::default();
    }
    write_status_file(data_dir, &CoreStatus::default());
    1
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
    let _life = lock_unpoison(&state.lifecycle);
    bump_generation(state);
    if wait {
        // 等待所有启动/运行任务真正退出后再清理全局资源与删除身份文件。
        if !wait_tasks(state, Duration::from_secs(12)) {
            return false;
        }
        reset_tun_state(state);
        if !shutdown_previous_device(state, true) {
            return false;
        }
        *lock_shared() = CoreStatus::default();
        if let Some(_held) = lock_unpoison(&state.identity_lease).take() {
            // 离开独占区之前清理状态，避免 UI 的空闲 stop 覆盖另一个进程的状态。
            publish_status();
        }
        return true;
    }
    reset_tun_state(state);
    let done = shutdown_previous_device(state, false);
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

/// 逐项删除并核实退出清理文件；已不存在视为幂等成功，返回假表示仍有残留（阻止旧会话复活）。
fn remove_logout_files_checked(data_dir: &str) -> bool {
    let base = data_dir.trim_end_matches('/');
    let mut ok = true;
    ok &= remove_checked(&keys_file_path(data_dir));
    ok &= remove_checked(&format!("{base}/{BACKUP_FILE_NAME}"));
    ok &= remove_checked(&identity_rollback_path(data_dir));
    ok &= remove_checked(&status_cache_path(data_dir));
    ok &= remove_checked(&status_file_path(data_dir));
    ok &= remove_checked(&format!("{base}/core_debug.log"));
    ok &= remove_checked(&format!("{base}/core_trace.log"));
    // netmap 缓存（当前身份与旧身份残留）
    if let Ok(entries) = std::fs::read_dir(base) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with("netmap_cache") || name == "status_cache.json" {
                let path = entry.path();
                match std::fs::remove_file(&path) {
                    Ok(()) => {}
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                    Err(_) => ok = false,
                }
            }
        }
    } else if std::path::Path::new(base).exists() {
        ok = false;
    }
    // 身份/备份/回滚写入留下的同目录临时副本
    ok &= remove_matching_files(
        base,
        &["tailscale_keys.json.", "identity_backup.json.", "identity_rollback.json.",
          "vpn_status.json.", "status_cache.json.", "logout.pending."],
        ".tmp",
    );
    let leftovers = [
        keys_file_path(data_dir),
        format!("{base}/{BACKUP_FILE_NAME}"),
        identity_rollback_path(data_dir),
        status_cache_path(data_dir),
        status_file_path(data_dir),
    ];
    for path in leftovers {
        if std::path::Path::new(&path).exists() {
            ok = false;
        }
    }
    ok
}

/// 退出登录：停稳内核并逐项核实删除节点身份、备份、缓存、临时副本与调试日志；全部清理成功返回 1。
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_logout(data_dir: *const c_char) -> i32 {
    logout_impl(data_dir, false)
}

/// Explicit local reset erases the persistent machine key as well as login state.
#[unsafe(no_mangle)]
pub extern "C" fn ymesh_forget_identity(data_dir: *const c_char) -> i32 {
    logout_impl(data_dir, true)
}

fn logout_impl(data_dir: *const c_char, forget: bool) -> i32 {
    ffi_guard(0, || {
        let Some(data_dir) = cstr_to_string_limited(data_dir, MAX_DIR_LEN) else {
            return 0;
        };
        let _guard = lock_identity();
        // 停稳未确认时不删除身份，避免运行中的旧内核回写密钥造成“复活”。
        if !stop_inner(true) {
            return 0;
        }
        let Some(_lease) = exclusive_identity(&data_dir) else { return 0 };
        let marker = cleanup_path(&data_dir);
        // A failed explicit reset must remain a reset on a later cleanup retry.
        let prior_forget = match std::fs::read(&marker) {
            Ok(bytes) if bytes == b"forget" => true,
            Ok(bytes) if bytes == b"pending" => false,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
            _ => return 0,
        };
        let forget = forget || prior_forget;
        let marker_value: &[u8] = if forget { b"forget" } else { b"pending" };
        if write_file_atomic_secure(&marker, marker_value).is_err() { return 0; }
        sync_parent_dir(&marker);
        let vault_cleared = !forget || machine_identity::clear().is_ok();
        if remove_logout_files_checked(&data_dir) && vault_cleared && remove_checked(&marker) {
            sync_parent_dir(&marker);
            1
        } else {
            0
        }
    })
}

#[cfg(test)]
#[path = "../tests/support/mod.rs"]
mod support;

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn reinstalled_device_reuses_only_machine_key() {
        let old = new_login_identity(None).expect("fresh identity");
        let machine = *old.key_state.machine_key.as_bytes();
        let next = new_login_identity(Some(machine)).expect("restore machine");
        assert!(next.key_state.machine_key.as_bytes() == old.key_state.machine_key.as_bytes());
        assert!(next.key_state.node_key.as_bytes() != old.key_state.node_key.as_bytes());
        assert!(next.key_state.network_lock_key.as_bytes() != old.key_state.network_lock_key.as_bytes());
        assert!(new_login_identity(Some([0; 32])).is_none());
        assert!(new_login_identity(None).unwrap().key_state.machine_key.as_bytes() != &machine);
    }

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
        assert!(!valid_auth_key("tskey-auth-"));
        assert!(!valid_auth_key("tskey-auth-a b"));
        assert!(!valid_auth_key("tskey-auth-\n"));
        assert!(!valid_auth_key(&"tskey-".to_string().repeat(400)));
    }

    #[test]
    fn identity_validation_rejects_garbage() {
        assert!(!validate_identity_bytes(b""));
        assert!(!validate_identity_bytes(b"not json"));
        assert!(!validate_identity_bytes(b"{}"));
        assert!(!validate_identity_bytes(b"[1,2,3]"));
        assert!(!validate_identity_bytes(br#"{"unrelated":true}"#));
        assert!(!validate_identity_bytes(br#"{"key_state":{}}"#));
        let valid = serde_json::to_vec(&serde_json::json!({
            "key_state": tailscale::keys::PersistState::default()
        }))
        .unwrap();
        assert!(validate_identity_bytes(&valid));
        assert!(!validate_identity_bytes(
            br#"{"key_state":{},"extra":1}"#
        ));
    }

    #[test]
    fn session_id_validation() {
        assert!(valid_session_id("abc-123_xy.z"));
        assert!(!valid_session_id(""));
        assert!(!valid_session_id("has space"));
        assert!(!valid_session_id(&"a".repeat(80)));
    }


    #[test]
    fn fnv_hash_is_stable() {
        assert_eq!(fnv1a64(b""), 0xcbf29ce484222325);
        assert_ne!(fnv1a64(b"a"), fnv1a64(b"b"));
    }

    // 测试从真实配置加载到停止的交接，暂停在创建联网 Device 之前。
    static CONFIG_READY: AtomicU64 = AtomicU64::new(0);
    pub(super) async fn pause_after_config(id: u64) -> bool {
        if lock_unpoison(&CONTROL_URL).is_some() { return false; }
        CONFIG_READY.store(id, Ordering::SeqCst);
        wait_generation_change(core_state().gen_watch.subscribe(), id).await;
        true
    }

    #[test]
    fn startup_reaches_config_before_cancellation() {
        let _test = lock_global();
        let state = core_state();
        let dir = fresh_test_dir("startup");
        let path = dir.to_str().unwrap();
        let keys = dir.join(KEY_FILE_NAME);
        assert!(!keys.exists());
        for warm in [false, true].repeat(10) {
            if warm { start_warm_inner(path.into(), None); }
            else { start_login_inner(path.into(), None, None); }
            let run = state.generation.load(Ordering::SeqCst);
            assert_eq!(*state.gen_watch.borrow(), run);
            let until = Instant::now() + Duration::from_secs(2);
            while CONFIG_READY.load(Ordering::SeqCst) != run {
                assert!(Instant::now() < until, "startup never reached config");
                std::thread::sleep(Duration::from_millis(2));
            }
            assert!(validate_identity_bytes(&std::fs::read(&keys).unwrap()));
            assert!(exclusive_identity(path).is_none());
            assert!(stop_inner(true));
            assert!(exclusive_identity(path).is_some());
        }
        let other = exclusive_identity(path).unwrap();
        let root = CString::new(path).unwrap();
        assert_eq!(ymesh_logout(root.as_ptr()), 0);
        assert!(keys.exists());
        drop(other);
        assert_eq!(ymesh_logout(root.as_ptr()), 1);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn oversized_key_never_starts_browser_login() {
        let _test = lock_global();
        let dir = fresh_test_dir("oversized-key");
        let root = CString::new(dir.to_str().unwrap()).unwrap();
        let key = CString::new(format!("tskey-auth-{}", "x".repeat(MAX_AUTH_KEY_LEN))).unwrap();
        ymesh_login_start(root.as_ptr(), key.as_ptr(), std::ptr::null());
        assert!(lock_shared().error.starts_with("authkey_rejected|"));
        assert_eq!(*lock_unpoison(&core_state().tasks), 0);
        assert!(!dir.join(KEY_FILE_NAME).exists());
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn interrupted_logout_blocks_start_until_retry() {
        let _test = lock_global();
        assert!(stop_inner(true));
        let dir = fresh_test_dir("interrupted-logout");
        let path = dir.to_str().unwrap();
        let root = CString::new(path).unwrap();
        let phase = || {
            let ptr = ymesh_identity_status(root.as_ptr());
            assert!(!ptr.is_null());
            let raw = unsafe { CString::from_raw(ptr) };
            serde_json::from_slice::<CoreStatus>(raw.to_bytes()).unwrap().phase
        };
        create_identity(&dir.join(KEY_FILE_NAME));
        assert_eq!(phase(), "valid");
        let blocked = dir.join(BACKUP_FILE_NAME);
        std::fs::create_dir(&blocked).unwrap();
        std::fs::write(dir.join("vpn_status.json.77.1.tmp"), b"old").unwrap();
        assert_eq!(ymesh_logout(root.as_ptr()), 0);
        assert_eq!(phase(), "cleanup");
        start_login_inner(path.into(), None, None);
        assert_eq!(lock_shared().phase, "error");
        assert!(!dir.join(KEY_FILE_NAME).exists());
        std::fs::remove_dir(blocked).unwrap();
        assert_eq!(ymesh_logout(root.as_ptr()), 1);
        assert_eq!(phase(), "missing");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn attach_timeout_retires_already_taken_request() {
        let _test = lock_global();
        let state = core_state();
        assert!(stop_inner(true));
        state.warm_alive.store(true, Ordering::SeqCst);
        let worker = std::thread::spawn(|| {
            let file = std::fs::File::open("/dev/null").unwrap();
            ymesh_attach_tun(file.as_raw_fd(), c"test-mount".as_ptr())
        });
        let until = Instant::now() + Duration::from_secs(2);
        let request = loop {
            if let Some(req) = lock_unpoison(&state.pending_attach).take() { break req; }
            assert!(Instant::now() < until);
            std::thread::yield_now();
        };
        assert_eq!(worker.join().unwrap(), 0);
        assert_ne!(state.mount_seq.load(Ordering::SeqCst), request.mount_seq);
        assert!(stop_inner(true));
    }

    static GLOBAL_TEST_LOCK: Mutex<()> = Mutex::new(());

    fn lock_global() -> MutexGuard<'static, ()> {
        GLOBAL_TEST_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn fresh_test_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "ymesh-unit-{}-{}-{}",
            tag,
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir(&dir).unwrap();
        dir
    }

    fn create_identity(path: &std::path::Path) -> Vec<u8> {
        let data = serde_json::to_vec(&serde_json::json!({
            "key_state": tailscale::keys::PersistState::default()
        })).unwrap();
        assert!(validate_identity_bytes(&data));
        std::fs::write(path, &data).unwrap();
        core_state().runtime.block_on(Config::default_with_key_file(path)).unwrap();
        assert!(std::fs::read(path).unwrap() == data);
        data
    }

    fn summary(id: &str, ipv4: &str) -> NodeSummary {
        NodeSummary {
            id: id.to_string(),
            hostname: "host-a".to_string(),
            dns_name: "host-a.tailnet.test.ts.net".to_string(),
            ipv4: ipv4.to_string(),
            ipv6: String::new(),
            status: "online".to_string(),
            last_seen: String::new(),
            key_expiry: String::new(),
            tailnet: "tailnet.test.ts.net".to_string(),
            latency_ms: -1,
        }
    }

    fn base_status() -> CoreStatus {
        CoreStatus {
            phase: "authorized".to_string(),
            ipv4: "100.64.0.5".to_string(),
            login_name: "alice@example.test".to_string(),
            display_name: "Alice".to_string(),
            avatar_url: "avatar-old".to_string(),
            cached: true,
            stale: true,
            updated_at_ms: 100,
            peers_synced_at_ms: 200,
            peers: vec![summary("old-peer", "100.64.0.9")],
            ..Default::default()
        }
    }

    /// 打开流后，首包在 `delay` 之后到达。
    async fn opened_with_map_after<T: Send + 'static>(
        delay: Duration,
        map: T,
    ) -> Result<Option<tokio::sync::oneshot::Receiver<T>>, ()> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            tokio::time::sleep(delay).await;
            let _ = tx.send(map);
        });
        Ok(Some(rx))
    }

    async fn after<T>(delay: Duration, value: T) -> T {
        tokio::time::sleep(delay).await;
        value
    }

    #[tokio::test(start_paused = true)]
    async fn slow_header_does_not_consume_first_map_body_budget() {
        let mut timing = ConnectTiming::default();
        let open = async {
            tokio::time::sleep(FIRST_MAP_WAIT + Duration::from_millis(60)).await;
            let (tx, rx) = tokio::sync::oneshot::channel();
            tx.send(42).unwrap();
            Ok::<_, ()>(Some(rx))
        };
        let query = async { panic!("首包已到，不应追加查询") };
        assert_eq!(first_snapshot(open, |_| true, query, &mut timing).await, Some(42));
        assert!(timing.stream_open_ms >= FIRST_MAP_WAIT.as_millis() as u64);
        assert_eq!(timing.query_ms, None);
    }

    #[tokio::test(start_paused = true)]
    async fn absent_or_stalled_first_map_allows_active_refresh() {
        let mut timing = ConnectTiming::default();
        let absent = async { Ok::<_, ()>(None) };
        let query = after(Duration::from_millis(5), Some(2));
        assert_eq!(first_snapshot(absent, |_| true, query, &mut timing).await, Some(2));
        assert!(timing.first_map_ms < FIRST_MAP_WAIT.as_millis() as u64, "没有首包可等");

        let (_tx, rx) = tokio::sync::oneshot::channel::<u8>();
        let stalled = async { Ok::<_, ()>(Some(rx)) };
        let query = after(Duration::from_millis(5), Some(3));
        assert_eq!(first_snapshot(stalled, |_| true, query, &mut timing).await, Some(3));
        assert!(timing.first_map_ms >= FIRST_MAP_WAIT.as_millis() as u64);
        assert!(timing.query_ms.is_some());
    }

    /// 首包刚错过等待窗口时，直接用它，不必等满一次主动查询。
    #[tokio::test(start_paused = true)]
    async fn late_first_map_beats_active_refresh() {
        let mut timing = ConnectTiming::default();
        let start = tokio::time::Instant::now();
        let open = opened_with_map_after(FIRST_MAP_WAIT + Duration::from_millis(50), "first");
        let query = after(Duration::from_millis(500), Some("query"));
        assert_eq!(first_snapshot(open, |_| true, query, &mut timing).await, Some("first"));
        assert!(start.elapsed() < FIRST_MAP_WAIT + Duration::from_millis(100));
        assert!(timing.query_ms.is_some(), "已追加的查询要如实记录");
    }

    /// 主动查询失败不代表首包不会来。
    #[tokio::test(start_paused = true)]
    async fn failed_active_refresh_keeps_waiting_for_first_map() {
        let mut timing = ConnectTiming::default();
        let open = opened_with_map_after(Duration::from_secs(2), "first");
        let query = after(Duration::from_millis(5), None);
        assert_eq!(first_snapshot(open, |_| true, query, &mut timing).await, Some("first"));
    }

    /// 不合格的首包（增量、过期、缺账号）不能作为连接成功的依据。
    #[tokio::test(start_paused = true)]
    async fn unacceptable_first_map_waits_for_active_refresh() {
        let mut timing = ConnectTiming::default();
        let start = tokio::time::Instant::now();
        let open = opened_with_map_after(Duration::ZERO, "delta");
        let query = after(Duration::from_millis(5), Some("query"));
        let accept = |map: &&str| *map != "delta";
        assert_eq!(first_snapshot(open, accept, query, &mut timing).await, Some("query"));
        assert!(start.elapsed() < FIRST_MAP_WAIT, "首包已判定不合格，应立即查询");
    }

    /// 建流、首包和查询共用同一上限，不能串联成多次超时。
    #[tokio::test(start_paused = true)]
    async fn first_snapshot_shares_one_deadline() {
        let mut timing = ConnectTiming::default();
        let start = tokio::time::Instant::now();
        let (_tx, rx) = tokio::sync::oneshot::channel::<u8>();
        let open = after(Duration::from_secs(5), Ok::<_, ()>(Some(rx)));
        let query = std::future::pending();
        assert_eq!(first_snapshot(open, |_| true, query, &mut timing).await, None);
        assert_eq!(start.elapsed().as_secs(), QUERY_TIMEOUT.as_secs());
    }

    #[test]
    fn first_map_must_be_received_during_this_mount_and_recently() {
        let start = Instant::now();
        let now = start + Duration::from_secs(4);
        assert!(initial_map_fresh(start, now, now));
        assert!(!initial_map_fresh(start, start - Duration::from_millis(1), start));
        assert!(!initial_map_fresh(start, start, now));
        assert!(!initial_map_fresh(start, now + Duration::from_millis(1), now));
    }

    #[test]
    fn startup_retry_is_bounded_but_does_not_delay_for_regular_poll() {
        assert!(refresh_due(None, false, false));
        assert!(!refresh_due(Some(Duration::ZERO), false, false));
        assert!(refresh_due(Some(Duration::from_millis(400)), false, false));
        assert!(!refresh_due(Some(Duration::from_secs(4)), true, false));
        assert!(refresh_due(Some(Duration::from_secs(5)), true, false));
        assert!(refresh_due(Some(Duration::ZERO), true, true));
    }

    #[test]
    fn refresh_evidence_requires_control_update_and_ipv4() {
        let mut shared = base_status();
        let unchanged = shared.clone();
        let no_control = RefreshEvidence {
            control_node: None,
            ipv4: Some("100.64.0.5".to_string()),
            profile: Some(("bob".to_string(), "Bob".to_string(), "pic".to_string())),
            peers: Some(vec![]),
        };
        assert!(!apply_refresh_evidence(&mut shared, &no_control, 900));
        assert_eq!(shared.updated_at_ms, unchanged.updated_at_ms);
        assert_eq!(shared.peers_synced_at_ms, unchanged.peers_synced_at_ms);
        assert!(shared.cached && shared.stale);
        assert_eq!(shared.phase, "authorized");
        assert_eq!(shared.peers.len(), 1);
        assert_eq!(shared.peers[0].id, "old-peer");

        let mut shared = base_status();
        let no_ip = RefreshEvidence {
            control_node: Some(summary("self-node", "100.64.0.6")),
            ipv4: None,
            profile: Some(("bob".to_string(), "Bob".to_string(), "pic".to_string())),
            peers: Some(vec![]),
        };
        assert!(!apply_refresh_evidence(&mut shared, &no_ip, 900));
        assert_eq!(shared.updated_at_ms, 100);
        assert_eq!(shared.peers_synced_at_ms, 200);
        assert!(shared.cached && shared.stale);
        assert_eq!(shared.peers.len(), 1);
        assert_eq!(shared.login_name, "alice@example.test");
    }

    #[test]
    fn refresh_without_peers_keeps_old_peer_list_and_sync_time() {
        let mut shared = base_status();
        shared.self_node = Some(summary("old-self", "100.64.0.5"));
        let evidence = RefreshEvidence {
            control_node: Some(summary("self-node", "100.64.0.6")),
            ipv4: Some("100.64.0.6".to_string()),
            profile: None,
            peers: None,
        };
        assert!(apply_refresh_evidence(&mut shared, &evidence, 1000));
        assert_eq!(shared.phase, "authorized");
        assert!(!shared.cached && !shared.stale);
        assert_eq!(shared.updated_at_ms, 1000);
        assert_eq!(shared.ipv4, "100.64.0.6");
        assert_eq!(shared.self_node.as_ref().unwrap().id, "self-node");
        assert_eq!(shared.peers.len(), 1);
        assert_eq!(shared.peers[0].id, "old-peer");
        assert_eq!(shared.peers_synced_at_ms, 200);
        assert!(!shared.profile_verified);
        assert_eq!(shared.login_name, "alice@example.test");
        assert_eq!(shared.display_name, "Alice");
    }

    #[test]
    fn refresh_with_valid_empty_peers_updates_list_and_peer_sync_time() {
        let mut shared = base_status();
        let evidence = RefreshEvidence {
            control_node: Some(summary("self-node", "100.64.0.6")),
            ipv4: Some("100.64.0.6".to_string()),
            profile: Some(("bob@example.test".to_string(), "Bob".to_string(), "pic".to_string())),
            peers: Some(vec![]),
        };
        assert!(apply_refresh_evidence(&mut shared, &evidence, 2000));
        assert_eq!(shared.updated_at_ms, 2000);
        assert_eq!(shared.peers_synced_at_ms, 2000);
        assert!(shared.peers.is_empty());
        assert!(shared.profile_verified);
        assert_eq!(shared.login_name, "bob@example.test");
        assert_eq!(shared.display_name, "Bob");
        assert_eq!(shared.avatar_url, "pic");
        assert_eq!(shared.self_node.as_ref().unwrap().ipv4, "100.64.0.6");
    }

    #[test]
    fn heartbeat_write_does_not_advance_sync_timestamps() {
        let dir = fresh_test_dir("heartbeat");
        let dir_text = dir.to_str().unwrap().to_string();
        let status = CoreStatus {
            phase: "authorized".to_string(),
            updated_at_ms: 111,
            peers_synced_at_ms: 222,
            heartbeat_ms: 0,
            auth_url: "https://login.example.test/secret".to_string(),
            ..Default::default()
        };
        write_status_file(&dir_text, &status);
        let saved = std::fs::read_to_string(status_file_path(&dir_text)).unwrap();
        let parsed: CoreStatus = serde_json::from_str(&saved).unwrap();
        assert!(parsed.heartbeat_ms > 0);
        assert_eq!(parsed.updated_at_ms, 111);
        assert_eq!(parsed.peers_synced_at_ms, 222);
        assert!(parsed.auth_url.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_readback_failure_preserves_last_usable_rollback() {
        let _guard = lock_global();
        let dir = fresh_test_dir("fail-all");
        let dir_text = dir.to_str().unwrap().to_string();
        let keys = dir.join(KEY_FILE_NAME);
        let backup = dir.join(BACKUP_FILE_NAME);
        let rollback = dir.join("identity_rollback.json");
        let old = create_identity(&keys);

        let other_dir = fresh_test_dir("fail-all-other");
        let new = create_identity(&other_dir.join(KEY_FILE_NAME));
        assert!(old != new);
        std::fs::write(&backup, &new).unwrap();

        failpoints::set(failpoints::FLAG_READBACK | failpoints::FLAG_ROLLBACK_WRITE | failpoints::FLAG_ROLLBACK_FALLBACK);
        let result = restore_identity_locked(&dir_text);
        failpoints::clear();

        assert_eq!(result, 0);
        assert!(!keys.exists(), "unverified new identity must be removed");
        assert!(std::fs::read(&rollback).unwrap() == old, "rollback must keep last usable copy");
        assert!(std::fs::read(&backup).unwrap() == new);
        assert!(recover_identity_files(&dir_text));
        assert!(std::fs::read(&keys).unwrap() == old);
        assert!(!rollback.exists());

        let _ = std::fs::remove_dir_all(&other_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_readback_failure_falls_back_to_old_identity_when_atomic_write_fails() {
        let _guard = lock_global();
        let dir = fresh_test_dir("fail-atomic");
        let dir_text = dir.to_str().unwrap().to_string();
        let keys = dir.join(KEY_FILE_NAME);
        let backup = dir.join(BACKUP_FILE_NAME);
        let rollback = dir.join("identity_rollback.json");
        let old = create_identity(&keys);

        let other_dir = fresh_test_dir("fail-atomic-other");
        let new = create_identity(&other_dir.join(KEY_FILE_NAME));
        assert!(old != new);
        std::fs::write(&backup, &new).unwrap();

        failpoints::set(failpoints::FLAG_READBACK | failpoints::FLAG_ROLLBACK_WRITE);
        let result = restore_identity_locked(&dir_text);
        failpoints::clear();

        assert_eq!(result, 0);
        assert!(std::fs::read(&keys).unwrap() == old, "fallback write restores old identity");
        assert!(!rollback.exists(), "verified rollback is cleaned up");
        assert!(std::fs::read(&backup).unwrap() == new);

        let _ = std::fs::remove_dir_all(&other_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn unrecoverable_rollback_blocks_warm_and_login_start() {
        let _guard = lock_global();
        let dir = fresh_test_dir("recover-block");
        let dir_text = dir.to_str().unwrap().to_string();
        let keys = dir.join(KEY_FILE_NAME);
        let rollback = dir.join("identity_rollback.json");
        std::fs::write(&rollback, b"not-a-valid-identity").unwrap();

        assert_eq!(restore_identity_locked(&dir_text), 0);
        assert!(!keys.exists());
        assert!(rollback.exists());

        start_warm_inner(dir_text.clone(), None);
        {
            let shared = lock_shared();
            assert_eq!(shared.phase, "error");
            assert_eq!(shared.error, "identity_recovery|rollback recovery failed");
        }
        assert!(!keys.exists());
        assert!(rollback.exists());

        start_login_inner(dir_text.clone(), None, None);
        {
            let shared = lock_shared();
            assert_eq!(shared.phase, "error");
            assert_eq!(shared.error, "identity_recovery|rollback recovery failed");
        }
        assert!(!keys.exists());
        assert!(rollback.exists());
        assert_eq!(ymesh_backup_identity(CString::new(dir_text.clone()).unwrap().as_ptr()), 0);
        assert!(!keys.exists());

        *lock_shared() = CoreStatus::default();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn warm_refuses_missing_or_invalid_identity_without_creating_keys() {
        let _guard = lock_global();
        let empty = fresh_test_dir("warm-missing");
        let empty_text = empty.to_str().unwrap().to_string();
        start_warm_inner(empty_text.clone(), None);
        {
            let shared = lock_shared();
            assert_eq!(shared.phase, "error");
            assert_eq!(shared.error, "keys_missing|key file missing");
        }
        assert!(!empty.join(KEY_FILE_NAME).exists());
        assert_eq!(*lock_unpoison(&core_state().tasks), 0);

        let bad = fresh_test_dir("warm-invalid");
        let bad_keys = bad.join(KEY_FILE_NAME);
        std::fs::write(&bad_keys, br#"{"unrelated":true}"#).unwrap();
        let before = std::fs::read(&bad_keys).unwrap();
        start_warm_inner(bad.to_str().unwrap().to_string(), None);
        {
            let shared = lock_shared();
            assert_eq!(shared.phase, "error");
            assert_eq!(shared.error, "keys_invalid|key file invalid");
        }
        assert!(std::fs::read(&bad_keys).unwrap() == before);
        assert_eq!(*lock_unpoison(&core_state().tasks), 0);

        *lock_shared() = CoreStatus::default();
        let _ = std::fs::remove_dir_all(&empty);
        let _ = std::fs::remove_dir_all(&bad);
    }

    #[test]
    fn reset_tun_state_advances_mount_generation_and_clears_session() {
        let _guard = lock_global();
        let state = core_state();
        let before = state.mount_seq.load(Ordering::SeqCst);
        {
            let mut shared = lock_shared();
            shared.session = "old-session".to_string();
            shared.attached = true;
            shared.stale = true;
            shared.updated_at_ms = 100;
        }
        state.attached.store(true, Ordering::SeqCst);
        state.detach_requested.store(true, Ordering::SeqCst);
        reset_tun_state(state);
        assert_eq!(state.mount_seq.load(Ordering::SeqCst), before + 1);
        assert!(!state.attached.load(Ordering::SeqCst));
        assert!(!state.detach_requested.load(Ordering::SeqCst));
        let shared = lock_shared();
        assert!(shared.session.is_empty());
        assert!(!shared.attached);
        assert!(!shared.stale);
        assert_eq!(shared.updated_at_ms, 0);
    }

    #[test]
    fn detach_tun_advances_mount_generation_and_wakes_pending_attach() {
        let _guard = lock_global();
        let state = core_state();
        let _ = stop_inner(true);
        let before = state.mount_seq.load(Ordering::SeqCst);
        let file = std::fs::File::open("/dev/null").unwrap();
        let uplink = dup_fd(file.as_raw_fd()).unwrap();
        let downlink = dup_fd(file.as_raw_fd()).unwrap();
        let (tx, rx) = std::sync::mpsc::sync_channel::<bool>(1);
        *lock_unpoison(&state.pending_attach) = Some(PendingAttach {
            seq: 777,
            mount_seq: before + 1,
            session: "test-session".to_string(),
            uplink_fd: uplink,
            downlink_fd: downlink,
            ack: tx,
        });
        {
            let mut shared = lock_shared();
            shared.phase = "authorized".to_string();
            shared.session = "test-session".to_string();
            shared.attached = true;
            shared.stale = true;
            shared.updated_at_ms = 500;
        }
        state.attached.store(true, Ordering::SeqCst);
        assert_eq!(ymesh_detach_tun(), 1);
        assert_eq!(state.mount_seq.load(Ordering::SeqCst), before + 1);
        assert_eq!(rx.try_recv(), Ok(false), "pending attach must be rejected");
        assert!(lock_unpoison(&state.pending_attach).is_none());
        assert!(state.detach_requested.load(Ordering::SeqCst));
        assert!(!state.attached.load(Ordering::SeqCst));
        {
            let shared = lock_shared();
            assert!(shared.session.is_empty());
            assert!(!shared.attached);
            assert!(!shared.stale);
            assert_eq!(shared.updated_at_ms, 0);
            assert_eq!(shared.phase, "idle");
        }
        *lock_shared() = CoreStatus::default();
    }

    #[test]
    fn logout_cancels_inflight_login_and_never_recreates_identity() {
        let _guard = lock_global();
        let _ = stop_inner(true);
        let dir = fresh_test_dir("logout-login");
        let root = CString::new(dir.to_str().unwrap()).unwrap();
        let keys = dir.join(KEY_FILE_NAME);
        let old = create_identity(&keys);
        assert!(validate_identity_bytes(&old));

        ymesh_login_start(root.as_ptr(), std::ptr::null(), std::ptr::null());
        let state = core_state();
        let wait_deadline = Instant::now() + Duration::from_secs(2);
        while *lock_unpoison(&state.tasks) == 0 && Instant::now() < wait_deadline {
            std::thread::sleep(Duration::from_millis(2));
        }
        let started = Instant::now();
        let result = ymesh_logout(root.as_ptr());
        let elapsed = started.elapsed();
        assert_eq!(result, 1);
        assert!(elapsed < Duration::from_secs(6), "logout must wait for old task to stop: {elapsed:?}");
        assert!(!keys.exists());
        std::thread::sleep(Duration::from_millis(300));
        assert!(!keys.exists(), "cancelled task must not recreate keys after logout");
        assert!(!dir.join(BACKUP_FILE_NAME).exists());
        assert!(!dir.join("identity_rollback.json").exists());
        assert_eq!(*lock_unpoison(&state.tasks), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn logout_cancels_inflight_warm_and_missing_warm_never_creates_identity() {
        let _guard = lock_global();
        let _ = stop_inner(true);

        let empty = fresh_test_dir("logout-warm-empty");
        let empty_root = CString::new(empty.to_str().unwrap()).unwrap();
        ymesh_warm_start(empty_root.as_ptr(), std::ptr::null());
        {
            let shared = lock_shared();
            assert_eq!(shared.phase, "error");
            assert_eq!(shared.error, "keys_missing|key file missing");
        }
        assert!(!empty.join(KEY_FILE_NAME).exists());
        assert_eq!(ymesh_logout(empty_root.as_ptr()), 1);
        std::thread::sleep(Duration::from_millis(100));
        assert!(!empty.join(KEY_FILE_NAME).exists(), "warm must not create identity for missing keys");

        let dir = fresh_test_dir("logout-warm-race");
        let root = CString::new(dir.to_str().unwrap()).unwrap();
        let keys = dir.join(KEY_FILE_NAME);
        let old = create_identity(&keys);
        assert!(validate_identity_bytes(&old));
        ymesh_warm_start(root.as_ptr(), std::ptr::null());
        let state = core_state();
        let wait_deadline = Instant::now() + Duration::from_secs(2);
        while *lock_unpoison(&state.tasks) == 0 && Instant::now() < wait_deadline {
            std::thread::sleep(Duration::from_millis(2));
        }
        let started = Instant::now();
        let result = ymesh_logout(root.as_ptr());
        let elapsed = started.elapsed();
        assert_eq!(result, 1);
        assert!(elapsed < Duration::from_secs(6), "logout must wait for warm task: {elapsed:?}");
        assert!(!keys.exists());
        std::thread::sleep(Duration::from_millis(300));
        assert!(!keys.exists(), "cancelled warm task must not recreate keys after logout");
        assert_eq!(*lock_unpoison(&state.tasks), 0);

        let _ = std::fs::remove_dir_all(&empty);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 设置后，内核连接这个本地假控制服务器，不再停在创建 Device 之前。
    static CONTROL_URL: Mutex<Option<String>> = Mutex::new(None);
    pub(super) fn use_test_control(config: &mut Config) {
        if let Some(url) = lock_unpoison(&CONTROL_URL).as_deref() {
            config.control_server_url = url.parse().unwrap();
        }
    }

    /// 从预热到挂载、卸载的完整内核，对接本地假控制服务器。
    struct TestCore {
        control: crate::support::FakeControl,
        dir: PathBuf,
        tun: std::os::unix::net::UnixDatagram,
        _tun_peer: std::os::unix::net::UnixDatagram,
        _server: tokio::runtime::Runtime,
        _global: MutexGuard<'static, ()>,
    }

    impl TestCore {
        fn warm(tag: &str) -> Self {
            let global = lock_global();
            assert!(stop_inner(true));
            let server = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2).enable_all().build().unwrap();
            let control = server.block_on(crate::support::FakeControl::start());
            *lock_unpoison(&CONTROL_URL) = Some(control.url.clone());
            let dir = fresh_test_dir(tag);
            let identity = serde_json::to_vec(&new_login_identity(None).unwrap()).unwrap();
            std::fs::write(dir.join(KEY_FILE_NAME), identity).unwrap();
            let (tun, peer) = std::os::unix::net::UnixDatagram::pair().unwrap();
            let core = Self { control, dir, tun, _tun_peer: peer, _server: server, _global: global };
            core.start();
            core
        }

        fn start(&self) {
            start_warm_inner(self.dir.to_str().unwrap().into(), None);
            self.wait_phase("warm");
        }

        fn attach(&self, session: &std::ffi::CStr) {
            assert_eq!(ymesh_attach_tun(self.tun.as_raw_fd(), session.as_ptr()), 1);
        }

        fn connect(&self, session: &std::ffi::CStr) {
            self.attach(session);
            self.wait_phase("authorized");
        }

        /// 等到指定阶段。界面把连接途中的 error 当作最终失败，所以途中不允许出现。
        fn wait_phase(&self, want: &str) {
            let until = Instant::now() + Duration::from_secs(5);
            loop {
                let (phase, cached, error) = {
                    let shared = lock_shared();
                    (shared.phase.clone(), shared.cached, shared.error.clone())
                };
                if phase == want && !cached { return; }
                assert!(phase != "error", "等待 {want} 时出错：{error}");
                assert!(phase != "authorized" || cached, "等待 {want} 时误报已连接");
                assert!(Instant::now() < until, "等待 {want} 超时，停在 {phase}");
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }

    impl Drop for TestCore {
        fn drop(&mut self) {
            stop_inner(true);
            *lock_unpoison(&CONTROL_URL) = None;
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn reconnect_is_confirmed_by_new_stream_without_registering() {
        let core = TestCore::warm("reconnect");
        core.connect(c"first");
        assert_eq!(ymesh_detach_tun(), 1);
        core.wait_phase("warm");
        core.connect(c"second");
        assert_eq!((core.control.registers(), core.control.streams()), (1, 2));
        assert_eq!(lock_shared().session, "second");
    }

    /// 离线期间密钥过期：要直接进入登录流程，不能先报告网络错误。
    #[test]
    fn expired_key_on_reconnect_leads_to_login() {
        let core = TestCore::warm("expired");
        core.connect(c"first");
        assert_eq!(ymesh_detach_tun(), 1);
        core.wait_phase("warm");
        core.control.behave(|b| {
            b.key_expiry = Some("2020-01-01T00:00:00Z");
            b.auth_url = Some("https://login.example.invalid/a/1");
        });
        core.attach(c"second");
        core.wait_phase("authorizing");
        assert_eq!(lock_shared().auth_url, "https://login.example.invalid/a/1");
    }

    /// 首包迟到时改由主动查询作答，同样不能把密钥已过期的节点当作已连接。
    #[test]
    fn expired_key_is_not_confirmed_by_query() {
        let core = TestCore::warm("expired-query");
        core.connect(c"first");
        assert_eq!(ymesh_detach_tun(), 1);
        core.wait_phase("warm");
        core.control.behave(|b| {
            b.first_map_delay = FIRST_MAP_WAIT * 2;
            b.key_expiry = Some("2020-01-01T00:00:00Z");
            b.auth_url = Some("https://login.example.invalid/a/1");
        });
        core.attach(c"second");
        core.wait_phase("authorizing");
    }

    /// 控制模块已停止的内核不能再报告“已预热”，否则下次连接要白等到超时。
    /// 停在 idle 会让扩展在连接前重建，且界面不会显示错误。
    #[test]
    fn dead_core_is_not_offered_for_next_connect() {
        let core = TestCore::warm("dead");
        // 首次注册连续失败后，控制模块会自行停止。
        core.control.behave(|b| b.reject_registers = true);
        core.attach(c"first");
        let device = lock_device().clone().unwrap();
        core_state().runtime.block_on(async {
            let stopped = async { while device.is_authorized().await.is_ok() {} };
            tokio::time::timeout(Duration::from_secs(5), stopped).await.expect("控制模块没有停止");
        });
        assert_eq!(ymesh_detach_tun(), 1);
        core.wait_phase("idle");
        assert!(!core_state().warm_alive.load(Ordering::SeqCst));

        core.control.behave(|b| b.reject_registers = false);
        core.start();
        core.connect(c"second");
    }
}
