#ifndef YMESH_CORE_H
#define YMESH_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** YMesh 内核版本号（静态字符串）。 */
const char *ymesh_core_version(void);

/**
 * 启动真实 tailscale-rs 内核并进入登录/连接流程。
 * - data_dir: 应用可写目录（存放节点密钥文件）
 * - auth_key: 可选；NULL 或空串表示交互式（浏览器）授权
 * - hostname: 可选；NULL 或空串使用默认主机名
 * 返回后通过 ymesh_status() 轮询阶段与结果。
 */
void ymesh_login_start(const char *data_dir, const char *auth_key, const char *hostname);

/** 与 ymesh_login_start 相同，但把内核接到外部 TUN fd（由 VpnExtension 创建）；返回后状态写入 vpn_status.json。 */
void ymesh_login_start_tun(const char *data_dir, const char *auth_key, const char *hostname, int32_t tun_fd);

/** 半预热启动：建立控制面传输/DERP/路径探测但不注册、不建 TUN。 */
void ymesh_warm_start(const char *data_dir, const char *hostname);

/** 把 TUN fd 挂载到预热中的内核并开始注册控制面；成功受理返回 1。 */
int32_t ymesh_attach_tun(int32_t tun_fd);

/** 卸载 TUN（保留预热内核与控制面连接，供快速重连）。 */
int32_t ymesh_detach_tun(void);

/** 读取 vpn_status.json（跨进程状态）；调用方使用 ymesh_free_string 释放。 */
char *ymesh_read_status_file(const char *data_dir);

/** 把 vpn_status.json 重置为 idle（启动 VPN 前清理旧状态）。 */
void ymesh_clear_status_file(const char *data_dir);

/** 备份/恢复本机节点身份（tailscale_keys.json <-> identity_backup.json）；成功返回 1。 */
int32_t ymesh_backup_identity(const char *data_dir);
int32_t ymesh_restore_identity(const char *data_dir);

/** 当前内核状态 JSON（调用方使用 ymesh_free_string 释放）。 */
char *ymesh_status(void);

/** 释放 ymesh_status 返回的字符串。 */
void ymesh_free_string(char *ptr);

/** 停止内核并回到空闲状态。 */
void ymesh_stop(void);

/** 退出登录：停止内核并删除本机节点密钥文件。 */
void ymesh_logout(const char *data_dir);

#ifdef __cplusplus
}
#endif

#endif
