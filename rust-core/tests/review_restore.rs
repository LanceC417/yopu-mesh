use std::ffi::CString;
use std::fs;
use std::path::PathBuf;
use std::sync::Mutex;

use tailscale::Config;
use ymesh_core::{ymesh_backup_identity, ymesh_logout, ymesh_restore_identity};

/// 身份文件测试共享进程内 CoreState，串行执行避免互相停止内核/改写状态。
static TEST_LOCK: Mutex<()> = Mutex::new(());

fn fresh_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "ymesh-review-{}-{}-{}",
        tag,
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    fs::create_dir(&dir).unwrap();
    dir
}

fn fixture(path: &std::path::Path) {
    let state = serde_json::json!({"key_state": tailscale::keys::PersistState::default()});
    fs::write(path, serde_json::to_vec(&state).unwrap()).unwrap();
}

#[tokio::test]
async fn invalid_backup_preserves_working_identity() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = fresh_dir("invalid");
    let root = CString::new(dir.as_os_str().as_encoded_bytes()).unwrap();
    let keys = dir.join("tailscale_keys.json");
    let backup = dir.join("identity_backup.json");

    fixture(&keys);
    Config::default_with_key_file(&keys).await.unwrap();
    let original = fs::read(&keys).unwrap();
    assert_eq!(ymesh_backup_identity(root.as_ptr()), 1);
    assert_eq!(ymesh_restore_identity(root.as_ptr()), 1);
    assert!(fs::read(&keys).unwrap() == original);
    Config::default_with_key_file(&keys).await.unwrap();

    fs::write(&backup, br#"{"unrelated":true}"#).unwrap();
    let result = ymesh_restore_identity(root.as_ptr());
    let preserved = fs::read(&keys).is_ok_and(|data| data == original);
    let readable = keys.is_file() && Config::default_with_key_file(&keys).await.is_ok();

    assert_eq!(ymesh_logout(root.as_ptr()), 1);
    assert!(!backup.exists() && !keys.exists());
    fs::remove_dir(&dir).unwrap();
    assert_eq!((result, preserved, readable), (0, true, true));
}

#[tokio::test]
async fn empty_shell_and_oversized_backups_are_rejected() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = fresh_dir("shell");
    let root = CString::new(dir.as_os_str().as_encoded_bytes()).unwrap();
    let keys = dir.join("tailscale_keys.json");
    let backup = dir.join("identity_backup.json");

    fixture(&keys);
    Config::default_with_key_file(&keys).await.unwrap();
    let original = fs::read(&keys).unwrap();

    for candidate in [
        br#"{"key_state":{}}"#.to_vec(),
        br#"{"key_state":{"machine_key":"","network_lock_key":"","node_key":""}}"#.to_vec(),
        vec![b'{'; 1024 * 1024 + 1],
    ] {
        fs::write(&backup, &candidate).unwrap();
        let result = ymesh_restore_identity(root.as_ptr());
        assert_eq!(result, 0);
        assert!(fs::read(&keys).unwrap() == original);
        assert!(Config::default_with_key_file(&keys).await.is_ok());
    }

    let backup_bytes = fs::read(&backup).unwrap();
    assert_eq!(backup_bytes, vec![b'{'; 1024 * 1024 + 1]);
    assert_eq!(ymesh_logout(root.as_ptr()), 1);
    assert!(!keys.exists() && !backup.exists());
    assert!(!dir.join("identity_rollback.json").exists());
    fs::remove_dir(&dir).unwrap();
}

#[tokio::test]
async fn backup_keeps_previous_valid_copy_when_source_corrupt() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = fresh_dir("backup");
    let root = CString::new(dir.as_os_str().as_encoded_bytes()).unwrap();
    let keys = dir.join("tailscale_keys.json");
    let backup = dir.join("identity_backup.json");

    fixture(&keys);
    Config::default_with_key_file(&keys).await.unwrap();
    assert_eq!(ymesh_backup_identity(root.as_ptr()), 1);
    let good_backup = fs::read(&backup).unwrap();
    let good_keys = fs::read(&keys).unwrap();

    fs::write(&keys, br#"{"unrelated":true}"#).unwrap();
    assert_eq!(ymesh_backup_identity(root.as_ptr()), 0);
    assert!(fs::read(&backup).unwrap() == good_backup);

    fs::write(&keys, &good_keys).unwrap();
    assert_eq!(ymesh_logout(root.as_ptr()), 1);
    assert!(!backup.exists() && !keys.exists());
    fs::remove_dir(&dir).unwrap();
}

#[tokio::test]
async fn interrupted_restore_recovers_rollback_then_restores() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = fresh_dir("recover");
    let root = CString::new(dir.as_os_str().as_encoded_bytes()).unwrap();
    let keys = dir.join("tailscale_keys.json");
    let backup = dir.join("identity_backup.json");
    let rollback = dir.join("identity_rollback.json");

    fixture(&keys);
    Config::default_with_key_file(&keys).await.unwrap();
    let identity_a = fs::read(&keys).unwrap();
    assert_eq!(ymesh_backup_identity(root.as_ptr()), 1);

    // 生成第二份身份作为候选备份
    let other_dir = fresh_dir("other");
    let other_keys = other_dir.join("tailscale_keys.json");
    fixture(&other_keys);
    Config::default_with_key_file(&other_keys).await.unwrap();
    let identity_b = fs::read(&other_keys).unwrap();
    fs::write(&backup, &identity_b).unwrap();

    // 模拟替换中途退出：原密钥已挪到回滚副本、目标文件暂缺
    fs::rename(&keys, &rollback).unwrap();
    assert!(!keys.exists());
    assert_eq!(ymesh_restore_identity(root.as_ptr()), 1);
    assert!(fs::read(&keys).unwrap() == identity_b);
    assert!(!rollback.exists());
    assert!(Config::default_with_key_file(&keys).await.is_ok());
    assert!(identity_a != identity_b);

    assert_eq!(ymesh_logout(root.as_ptr()), 1);
    assert!(!keys.exists() && !backup.exists() && !rollback.exists());
    fs::remove_dir(&dir).unwrap();
    fs::remove_file(&other_keys).unwrap();
    fs::remove_dir(&other_dir).unwrap();
}
