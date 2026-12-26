//! 本地假控制服务器：监听 127.0.0.1，按真实协议（/key、TS2021 升级、Noise、HTTP/2）应答，
//! 供测试统计注册与建流次数，并制造拒绝、断流、断连和迟到的首包。
#![allow(dead_code)]

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::{Engine, engine::general_purpose::STANDARD};
use bytes::{Bytes, BytesMut};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;
use tokio_util::codec::Framed;
use ts_control_noise::BiCodec;
use ts_keys::MachineKeyPair;
use ts_noise::ik::ReceivedHandshake;

pub const LOGIN: &str = "tester@example.invalid";

/// 对一次长连接 map 请求制造的故障。
#[derive(Clone, Copy)]
pub enum StreamFault {
    /// 断开整条 TCP 连接。
    Drop,
    /// 一直不应答，模拟换网后已失效但未报错的连接。
    Stall,
    /// 应答成功后不发任何内容就结束。
    Empty,
}

/// 可在测试中途调整的应答方式。
#[derive(Clone, Default)]
pub struct Behaviour {
    /// 注册未发生过新的一次之前，拒绝长连接 map 请求（模拟服务端已忘记此节点）。
    pub reject_streams_until_register: bool,
    /// 注册请求一律返回服务端错误。
    pub reject_registers: bool,
    pub register_delay: Duration,
    /// 拒绝不带 Stream 的增量上报（端点、延迟）。
    pub reject_updates: bool,
    pub update_delay: Duration,
    /// 依次作用于后续长连接 map 请求的故障。
    pub faults: VecDeque<StreamFault>,
    /// 首包在响应头之后延迟多久发出。
    pub first_map_delay: Duration,
    /// 主动查询的应答延迟。
    pub query_delay: Duration,
    /// 本机节点密钥的到期时间（RFC 3339）。
    pub key_expiry: Option<&'static str>,
    /// 设置后，注册应答改为要求用户打开该地址登录。
    pub auth_url: Option<&'static str>,
}

#[derive(Default)]
pub struct Counters {
    pub connections: AtomicUsize,
    pub registers: AtomicUsize,
    pub streams: AtomicUsize,
    pub queries: AtomicUsize,
    pub updates: AtomicUsize,
    pub followups: AtomicUsize,
}

struct Shared {
    key: MachineKeyPair,
    counters: Counters,
    behaviour: Mutex<Behaviour>,
    refuse: AtomicBool,
    /// 递增即结束当前所有长连接 map 流。
    end_streams: watch::Sender<u64>,
    /// 递增即答复当前所有等待登录结果的长轮询。
    answer_followups: watch::Sender<u64>,
    /// 递增即断开当前所有 TCP 连接。
    drop_connections: watch::Sender<u64>,
}

pub struct FakeControl {
    pub url: String,
    shared: Arc<Shared>,
    accept: tokio::task::JoinHandle<()>,
}

impl Drop for FakeControl {
    fn drop(&mut self) {
        self.accept.abort();
    }
}

impl FakeControl {
    pub async fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let shared = Arc::new(Shared {
            key: MachineKeyPair::random(),
            counters: Counters::default(),
            behaviour: Mutex::default(),
            refuse: AtomicBool::new(false),
            end_streams: watch::channel(0).0,
            answer_followups: watch::channel(0).0,
            drop_connections: watch::channel(0).0,
        });
        let accept = tokio::spawn({
            let shared = shared.clone();
            async move {
                while let Ok((stream, _)) = listener.accept().await {
                    shared.counters.connections.fetch_add(1, SeqCst);
                    if shared.refuse.load(SeqCst) {
                        continue;
                    }
                    let shared = shared.clone();
                    tokio::spawn(async move {
                        let mut dropped = shared.drop_connections.subscribe();
                        tokio::select! {
                            _ = serve(stream, shared) => {}
                            _ = dropped.changed() => {}
                        }
                    });
                }
            }
        });
        Self { url, shared, accept }
    }

    pub fn behave(&self, change: impl FnOnce(&mut Behaviour)) {
        change(&mut self.shared.behaviour.lock().unwrap());
    }

    pub fn connections(&self) -> usize {
        self.shared.counters.connections.load(SeqCst)
    }
    pub fn registers(&self) -> usize {
        self.shared.counters.registers.load(SeqCst)
    }
    pub fn streams(&self) -> usize {
        self.shared.counters.streams.load(SeqCst)
    }
    pub fn queries(&self) -> usize {
        self.shared.counters.queries.load(SeqCst)
    }
    pub fn updates(&self) -> usize {
        self.shared.counters.updates.load(SeqCst)
    }

    pub fn followups(&self) -> usize {
        self.shared.counters.followups.load(SeqCst)
    }

    /// 答复所有等待登录结果的长轮询，内容由当前 `auth_url` 决定。
    pub fn answer_followups(&self) {
        self.shared.answer_followups.send_modify(|n| *n += 1);
    }

    /// 正常结束所有 map 长连接，保留底层连接。
    pub fn end_streams(&self) {
        self.shared.end_streams.send_modify(|n| *n += 1);
    }

    /// 断开所有连接；`refuse` 为真时，之后的新连接也立即断开。
    pub fn cut(&self, refuse: bool) {
        self.shared.refuse.store(refuse, SeqCst);
        self.shared.drop_connections.send_modify(|n| *n += 1);
    }

    pub fn recover(&self) {
        self.shared.refuse.store(false, SeqCst);
    }
}

/// 在期限内轮询条件，避免用固定睡眠猜时间。
pub async fn eventually(what: &str, limit: Duration, mut check: impl FnMut() -> bool) {
    let result = tokio::time::timeout(limit, async {
        while !check() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
    assert!(result.is_ok(), "等待超时：{what}");
}

async fn read_head(stream: &mut TcpStream) -> Option<String> {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(stream.read_u8().await.ok()?);
    }
    String::from_utf8(head).ok()
}

async fn serve(mut stream: TcpStream, shared: Arc<Shared>) -> Option<()> {
    stream.set_nodelay(true).ok()?;
    let init = loop {
        let head = read_head(&mut stream).await?;
        // 客户端发的是绝对地址形式的请求行（GET http(s)://host/key?v=…）。
        if head.starts_with("GET ") && head.contains("/key?v=") {
            let key = shared.key.public.to_string();
            let body = json!({"legacyPublicKey": key, "publicKey": key}).to_string();
            let reply = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len());
            stream.write_all(reply.as_bytes()).await.ok()?;
        } else {
            let line = head
                .lines()
                .find(|line| line.to_ascii_lowercase().starts_with("x-tailscale-handshake:"))?;
            break STANDARD.decode(line.split_once(':')?.1.trim()).ok()?;
        }
    };

    // 2 字节协议版本 + 3 字节消息头 + Noise IK 首包。
    let mut packet = init.get(5..)?.to_vec();
    let prologue = format!(
        "Tailscale Control Protocol v{}",
        ts_capabilityversion::CapabilityVersion::CURRENT
    );
    let handshake =
        ReceivedHandshake::new(&mut packet, prologue.as_bytes(), &shared.key.to_x25519_dalek())?;
    let mut response = [0u8; ReceivedHandshake::RESP_SIZE];
    let session = handshake.finish(&mut response);
    let mut reply = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: tailscale-control-protocol\r\nConnection: upgrade\r\n\r\n".to_vec();
    reply.push(2);
    reply.extend((response.len() as u16).to_be_bytes());
    reply.extend(response);
    stream.write_all(&reply).await.ok()?;

    // Noise 记录与明文 HTTP/2 字节之间用内存管道桥接。
    let (plain, bridge) = tokio::io::duplex(256 * 1024);
    let (mut sink, mut source) = Framed::new(stream, BiCodec::from(session)).split();
    let (mut from_h2, mut to_h2) = tokio::io::split(bridge);
    let inbound = async {
        while let Some(Ok(chunk)) = source.next().await {
            if to_h2.write_all(&chunk).await.is_err() {
                break;
            }
        }
    };
    let outbound = async {
        let mut buf = vec![0u8; 16 * 1024];
        while let Ok(n) = from_h2.read(&mut buf).await {
            if n == 0 || sink.send(Bytes::copy_from_slice(&buf[..n])).await.is_err() {
                break;
            }
        }
    };
    tokio::select! {
        _ = inbound => {}
        _ = outbound => {}
        _ = serve_h2(plain, shared) => {}
    }
    Some(())
}

async fn serve_h2(io: tokio::io::DuplexStream, shared: Arc<Shared>) -> Option<()> {
    let mut conn = h2::server::handshake(io).await.ok()?;
    let mut tasks = tokio::task::JoinSet::new();
    let (hangup_tx, mut hangup) = tokio::sync::mpsc::channel::<()>(1);
    loop {
        tokio::select! {
            request = conn.accept() => {
                let (request, respond) = request?.ok()?;
                tasks.spawn(handle(request, respond, shared.clone(), hangup_tx.clone()));
            }
            _ = hangup.recv() => return None,
        }
    }
}

fn status(code: u16) -> http::Response<()> {
    http::Response::builder().status(code).body(()).unwrap()
}

fn map_frame(request: &Value, behaviour: &Behaviour) -> Bytes {
    let mut node = json!({
        "ID": 1, "StableID": "n1", "Name": "phone.tail.example.", "User": 7,
        "Key": request["NodeKey"], "DiscoKey": request["DiscoKey"],
        "Addresses": ["100.64.0.5/32", "fd7a:115c:a1e0::5/128"],
        "Online": true, "MachineAuthorized": true,
    });
    if let Some(expiry) = behaviour.key_expiry {
        node["KeyExpiry"] = json!(expiry);
    }
    let body = json!({
        "Node": node, "Peers": [], "Domain": "tail.example",
        "UserProfiles": [{"ID": 7, "LoginName": LOGIN, "DisplayName": "Tester"}],
        "DERPMap": {"Regions": {}},
    })
    .to_string();
    let mut frame = BytesMut::with_capacity(body.len() + 4);
    frame.extend_from_slice(&(body.len() as u32).to_le_bytes());
    frame.extend_from_slice(body.as_bytes());
    frame.freeze()
}

async fn handle(
    request: http::Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
    shared: Arc<Shared>,
    hangup: tokio::sync::mpsc::Sender<()>,
) -> Option<()> {
    let path = request.uri().path().to_string();
    let mut body = request.into_body();
    let mut raw = Vec::new();
    while let Some(chunk) = body.data().await {
        let chunk = chunk.ok()?;
        body.flow_control().release_capacity(chunk.len()).ok()?;
        raw.extend_from_slice(&chunk);
    }
    let json: Value = serde_json::from_slice(&raw).ok()?;

    if path == "/machine/register" {
        if json["Followup"].as_str().is_some_and(|url| !url.is_empty()) {
            let mut answer = shared.answer_followups.subscribe();
            shared.counters.followups.fetch_add(1, SeqCst);
            answer.changed().await.ok()?;
        } else {
            let delay = shared.behaviour.lock().unwrap().register_delay;
            shared.counters.registers.fetch_add(1, SeqCst);
            tokio::time::sleep(delay).await;
        }
        let (rejected, auth_url) = {
            let mut behaviour = shared.behaviour.lock().unwrap();
            behaviour.reject_streams_until_register = false;
            (behaviour.reject_registers, behaviour.auth_url)
        };
        if rejected {
            respond.send_response(status(500), true).ok()?;
            return Some(());
        }
        let body = json!({
            "User": {"ID": 7}, "Login": {"ID": 7, "Provider": "test", "LoginName": LOGIN},
            "NodeKeyExpired": false, "MachineAuthorized": auth_url.is_none(),
            "AuthURL": auth_url.unwrap_or(""), "Error": "",
        });
        let mut send = respond.send_response(status(200), false).ok()?;
        send.send_data(body.to_string().into(), true).ok()?;
        return Some(());
    }

    let behaviour = shared.behaviour.lock().unwrap().clone();
    if json["Stream"] != json!(true) {
        if json["OmitPeers"] == json!(true) {
            shared.counters.updates.fetch_add(1, SeqCst);
            tokio::time::sleep(behaviour.update_delay).await;
            let code = if behaviour.reject_updates { 500 } else { 200 };
            respond.send_response(status(code), true).ok()?;
            return Some(());
        }
        shared.counters.queries.fetch_add(1, SeqCst);
        tokio::time::sleep(behaviour.query_delay).await;
        let mut send = respond.send_response(status(200), false).ok()?;
        send.send_data(map_frame(&json, &behaviour), true).ok()?;
        return Some(());
    }

    shared.counters.streams.fetch_add(1, SeqCst);
    let fault = shared.behaviour.lock().unwrap().faults.pop_front();
    match fault {
        Some(StreamFault::Drop) => {
            hangup.send(()).await.ok()?;
            return None;
        }
        Some(StreamFault::Stall) => std::future::pending::<()>().await,
        Some(StreamFault::Empty) => {
            respond.send_response(status(200), true).ok()?;
            return Some(());
        }
        None => {}
    }
    if behaviour.reject_streams_until_register {
        respond.send_response(status(401), true).ok()?;
        return Some(());
    }
    let mut end = shared.end_streams.subscribe();
    let mut send = respond.send_response(status(200), false).ok()?;
    tokio::time::sleep(behaviour.first_map_delay).await;
    send.send_data(map_frame(&json, &behaviour), false).ok()?;
    tokio::select! {
        _ = end.changed() => { send.send_data(Bytes::new(), true).ok()?; }
        _ = std::future::poll_fn(|cx| send.poll_reset(cx)) => {}
    }
    Some(())
}
