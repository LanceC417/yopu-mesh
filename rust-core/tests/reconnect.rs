//! 关闭再打开开关、控制连接中断后的恢复行为。全部走本地假控制服务器。

mod support;

use std::future::Future;
use std::time::Duration;

use support::{FakeControl, StreamFault, eventually};
use tailscale::{AuthState, Config, Device, PeerUpdate};

const LIMIT: Duration = Duration::from_secs(5);

/// 每个等待都有期限：卡住时指出是哪一步，而不是让整个测试挂起。
async fn within<T>(what: &str, work: impl Future<Output = T>) -> T {
    match tokio::time::timeout(LIMIT, work).await {
        Ok(value) => value,
        Err(_) => panic!("等待超时：{what}"),
    }
}

async fn warm_device(control: &FakeControl) -> Device {
    let config = Config {
        control_server_url: control.url.parse().unwrap(),
        requested_hostname: Some("ymesh-test".to_string()),
        defer_registration: true,
        ..Default::default()
    };
    within("创建内核", Device::new(&config, None)).await.unwrap()
}

async fn wait_authorized(device: &Device) {
    let auth = within("授权", device.is_authorized()).await.unwrap();
    assert!(matches!(auth, AuthState::Authorized));
}

/// 上线并等到本次连接的实时首包，与 rust-core 判定“已连接”的依据一致。
async fn connect(device: &Device) {
    within("上线", device.go_online()).await.unwrap();
    wait_authorized(device).await;
    let first = within("取首包接收器", device.take_initial_map_receiver()).await.unwrap();
    let (_, map) = within("首包", first.expect("没有首包接收器")).await.unwrap();
    assert!(map.node.is_some());
    assert!(matches!(map.peer_update, Some(PeerUpdate::Full(_))));
}

async fn disconnect(device: &Device) {
    within("离线", device.go_offline()).await.unwrap();
}

/// 控制模块仍在工作且处于已注册状态：主动查询能拿到完整应答。
async fn assert_live(device: &Device) {
    wait_authorized(device).await;
    let map = within("主动查询", device.refresh_snapshot()).await.unwrap();
    assert!(map.is_some_and(|map| map.node.is_some()));
}

macro_rules! cases {
    ($($(#[$meta:meta])* async fn $name:ident() $body:block)*) => {$(
        $(#[$meta])*
        #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
        async fn $name() $body
    )*};
}

cases! {
    async fn stalled_initial_registration_redials_and_recovers() {
        let control = FakeControl::start().await;
        control.behave(|b| b.register_delay = Duration::from_secs(60));
        let device = warm_device(&control).await;
        within("上线", device.go_online()).await.unwrap();
        eventually("首次注册", LIMIT, || control.registers() == 1).await;
        control.behave(|b| b.register_delay = Duration::ZERO);
        eventually("超时后重新注册", Duration::from_secs(15), || control.registers() >= 2).await;
        connect(&device).await;
        assert!(control.connections() >= 2, "挂死的控制连接需要重新拨号");
    }

    async fn reconnect_reuses_registration() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        assert_eq!((control.registers(), control.streams()), (1, 1));

        disconnect(&device).await;
        connect(&device).await;

        assert_eq!(control.streams(), 2, "重连必须打开新的实时流");
        assert_eq!(control.registers(), 1, "同一内核重连不应再次注册");
        assert_eq!(control.connections(), 1, "重连应复用原控制连接");
    }

    /// 预热期间控制连接被服务端关掉：重新拨号即可，节点身份没有变，不必重新注册。
    async fn lost_idle_connection_is_redialed_without_registering() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;

        control.cut(false);
        connect(&device).await;

        assert_eq!((control.connections(), control.registers()), (2, 1));
    }

    /// 设备在离线期间被管理员删除：必须退回注册流程，不能停在失败状态。
    async fn rejected_reconnect_registers_again() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;

        control.behave(|b| b.reject_streams_until_register = true);
        connect(&device).await;

        assert_eq!((control.connections(), control.registers()), (1, 2));
    }

    /// 被删除且需要重新登录时，要报告登录地址，而不是先报告“已授权”。
    async fn rejected_reconnect_reports_login_url() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;

        control.behave(|b| {
            b.reject_streams_until_register = true;
            b.auth_url = Some("https://login.example.invalid/a");
        });
        within("上线", device.go_online()).await.unwrap();

        let auth = within("授权", device.is_authorized()).await.unwrap();
        assert!(matches!(auth, AuthState::NotAuthorized(url) if url.path() == "/a"));
        assert_eq!(control.streams(), 2, "应先尝试直接恢复，被拒后才注册");
    }

    async fn known_expired_key_registers_again() {
        let control = FakeControl::start().await;
        control.behave(|b| b.key_expiry = Some("2020-01-01T00:00:00Z"));
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;
        connect(&device).await;
        assert_eq!((control.registers(), control.streams()), (2, 2));
    }

    /// 密钥在离线期间才过期：首包揭示后重新注册，且不把这份首包当作连接成功的依据。
    async fn key_expired_while_offline_registers_again() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;

        control.behave(|b| b.key_expiry = Some("2020-01-01T00:00:00Z"));
        within("上线", device.go_online()).await.unwrap();
        wait_authorized(&device).await;
        let first = within("取首包接收器", device.take_initial_map_receiver()).await.unwrap();
        if control.streams() == 2 {
            assert!(within("首包", first.expect("没有首包接收器")).await.is_err());
        }
        eventually("重新注册", LIMIT, || control.registers() == 2).await;
        eventually("重新建流", LIMIT, || control.streams() == 3).await;
    }

    /// 控制面用零值时间表示“永不过期”。
    async fn zero_expiry_means_never_expires() {
        let control = FakeControl::start().await;
        control.behave(|b| b.key_expiry = Some("0001-01-01T00:00:00Z"));
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;
        connect(&device).await;
        assert_eq!(control.registers(), 1);
    }

    /// 换网后旧连接既不应答也不报错：限时放弃并重新拨号。
    async fn unresponsive_idle_connection_is_replaced() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;

        control.behave(|b| b.faults.push_back(StreamFault::Stall));
        connect(&device).await;

        assert_eq!(control.connections(), 2);
    }

    /// 直接恢复的流没给出任何内容就结束：下一次必须走注册，不能反复空转。
    async fn reconnect_without_content_registers_again() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;
        disconnect(&device).await;

        control.behave(|b| b.faults.push_back(StreamFault::Empty));
        within("上线", device.go_online()).await.unwrap();

        eventually("重新注册", LIMIT, || control.registers() == 2).await;
        eventually("重新建流", LIMIT, || control.streams() == 3).await;
        assert_live(&device).await;
    }

    async fn ended_stream_recovers() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;

        control.end_streams();

        eventually("重新建流", LIMIT, || control.streams() == 2).await;
        assert_live(&device).await;
    }

    async fn outage_recovers_when_network_returns() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;

        control.cut(true);
        eventually("断网期间持续重拨", LIMIT, || control.connections() >= 5).await;
        control.recover();

        eventually("重新建流", LIMIT, || control.streams() == 2).await;
        assert_live(&device).await;
    }

    async fn connection_lost_while_opening_first_stream_recovers() {
        let control = FakeControl::start().await;
        control.behave(|b| b.faults.push_back(StreamFault::Drop));
        let device = warm_device(&control).await;
        connect(&device).await;
        assert_eq!(control.streams(), 2);
    }

    /// 用户已关闭开关：断线恢复不得把设备重新带上线。
    async fn offline_cancels_recovery() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;

        control.cut(true);
        eventually("开始重拨", LIMIT, || control.connections() >= 2).await;
        disconnect(&device).await;
        control.recover();
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(control.streams(), 1);

        connect(&device).await;
        assert_eq!(control.streams(), 2);
    }

    /// 服务端拒绝增量上报（端点、延迟）只影响这一次上报。
    async fn rejected_update_keeps_control_running() {
        let control = FakeControl::start().await;
        control.behave(|b| b.reject_updates = true);
        let device = warm_device(&control).await;
        connect(&device).await;

        eventually("上报端点", LIMIT, || control.updates() >= 1).await;
        assert_live(&device).await;
    }

    /// 端点/DERP 上报迟迟无响应时不能阻塞控制 actor 的上线/离线或读取新鲜首包。
    async fn slow_update_does_not_block_disconnect_or_reconnect() {
        let control = FakeControl::start().await;
        control.behave(|b| b.update_delay = Duration::from_secs(8));
        let device = warm_device(&control).await;
        within("上线", device.go_online()).await.unwrap();
        eventually("端点上报已发出", LIMIT, || control.updates() >= 1).await;
        let begin = tokio::time::Instant::now();
        tokio::time::timeout(Duration::from_millis(500), device.go_offline()).await
            .expect("慢端点上报堵住了离线命令").unwrap();
        assert!(begin.elapsed() < Duration::from_millis(500));
        control.behave(|b| b.update_delay = Duration::ZERO);
        connect(&device).await;
        assert_eq!(control.registers(), 1, "重连仍须复用登记");
        assert_live(&device).await;
    }

    /// 慢查询期间，控制模块要能继续处理其他请求和推送。
    async fn slow_query_does_not_block_control() {
        let control = FakeControl::start().await;
        let device = warm_device(&control).await;
        connect(&device).await;

        control.behave(|b| b.query_delay = Duration::from_secs(2));
        let slow = tokio::spawn({
            let device = device.clone();
            async move { device.refresh_snapshot().await }
        });
        eventually("查询已发出", LIMIT, || control.queries() == 1).await;
        let quick = tokio::time::timeout(Duration::from_millis(500), device.self_node()).await;
        assert!(quick.is_ok(), "慢查询堵住了控制模块");
        assert!(within("慢查询", slow).await.unwrap().unwrap().is_some());
    }

    /// 上一次上线留下的登录等待迟到返回时，不得改写当前连接的授权状态。
    async fn stale_login_prompt_is_ignored() {
        let control = FakeControl::start().await;
        control.behave(|b| b.auth_url = Some("https://login.example.invalid/a"));
        let device = warm_device(&control).await;
        within("上线", device.go_online()).await.unwrap();
        let auth = within("授权", device.is_authorized()).await.unwrap();
        assert!(matches!(auth, AuthState::NotAuthorized(_)));
        eventually("等待登录", LIMIT, || control.followups() == 1).await;

        disconnect(&device).await;
        control.behave(|b| b.auth_url = None);
        connect(&device).await;

        control.behave(|b| b.auth_url = Some("https://login.example.invalid/b"));
        control.answer_followups();
        // The offline transition cancels the previous long poll. Even if the old server
        // synthesizes a new URL, the old task must not start another followup.
        tokio::time::sleep(Duration::from_millis(250)).await;
        assert_eq!(control.followups(), 1);
        wait_authorized(&device).await;
    }
}
