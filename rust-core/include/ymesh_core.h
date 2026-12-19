#ifndef YMESH_CORE_H
#define YMESH_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * YMesh 内核版本号（返回静态字符串，调用方不得释放，也不要传给 ymesh_free_string）。
 */
const char *ymesh_core_version(void);

/**
 * 启动真实 tailscale-rs 内核并进入登录/连接流程（UI 进程登录用）。
 * - data_dir: 应用可写目录（存放节点密钥文件）
 * - auth_key: 可选；NULL 或空串表示交互式（浏览器）授权；非空时必须以 tskey- 开头
 * - hostname: 可选；NULL 或空串使用默认主机名
 * 返回后通过 ymesh_status() 轮询阶段与结果。
 */
void ymesh_login_start(const char *data_dir, const char *auth_key, const char *hostname);

/**
 * 预热启动：启动内核并建立控制面传输连接、DERP/路径/隧道会话能力，但不建 TUN、不注册控制面；
 * 空闲预热态保持本机在 tailnet 离线，收到 ymesh_attach_tun 后复用该连接注册上线。
 */
void ymesh_warm_start(const char *data_dir, const char *hostname);

/**
 * 把 TUN fd 挂载到预热中的内核并触发上线。
 *
 * 所有权契约：
 * - 本函数不会关闭或接管调用方的 tun_fd；内部会用 F_DUPFD_CLOEXEC 复制自有副本，
 *   调用方仍拥有自己的 fd 并可随时关闭。
 * - 只有预热运行时存活、自有副本被主循环确认消费后才返回 1；预热未就绪/超时返回 0，
 *   此时不会留下悬挂的 fd。
 * - 同一个真实 TUN 重复 attach 会替换上一次的挂载。
 */
int32_t ymesh_attach_tun(int32_t tun_fd);

/**
 * 卸载 TUN：停止并等待上行读线程退出、关闭内部自有 fd 副本（不会关闭调用方 fd），
 * 保留内核、DERP 与隧道会话供快速重连。建议在销毁 VPN 连接之前调用。
 */
int32_t ymesh_detach_tun(void);

/** 读取 vpn_status.json（跨进程状态）；返回堆字符串，调用方必须用 ymesh_free_string 释放。 */
char *ymesh_read_status_file(const char *data_dir);

/** 备份/恢复本机节点身份（tailscale_keys.json <-> identity_backup.json）；成功返回 1。 */
int32_t ymesh_backup_identity(const char *data_dir);
/** 恢复前会停稳内核、校验备份内容并清除旧状态/netmap 缓存；失败返回 0。 */
int32_t ymesh_restore_identity(const char *data_dir);

/** 当前内核状态 JSON（返回堆字符串，调用方使用 ymesh_free_string 释放）。 */
char *ymesh_status(void);

/** 释放 ymesh_status / ymesh_read_status_file 返回的堆字符串。 */
void ymesh_free_string(char *ptr);

/** 停止内核并回到空闲状态（不等待关闭完成）。 */
void ymesh_stop(void);

/** 请求立即刷新一次状态与延迟测量（前台回到应用时调用）；返回 1 表示已受理。 */
int32_t ymesh_refresh_now(void);

/** 停止内核并等待优雅关闭完成（最多约 6 秒）；返回 1 表示已确认停止。 */
int32_t ymesh_stop_and_wait(void);

/** 退出登录：停稳内核并删除节点密钥、身份备份、状态/设备缓存与调试日志。 */
void ymesh_logout(const char *data_dir);

#ifdef __cplusplus
}
#endif

#endif
