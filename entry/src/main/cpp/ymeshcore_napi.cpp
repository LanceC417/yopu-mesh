#include <napi/native_api.h>

#include <string>

#include "ymesh_core.h"

namespace {

std::string GetUtf8(napi_env env, napi_value value) {
  char buffer[1024] = {0};
  size_t copied = 0;
  if (napi_get_value_string_utf8(env, value, buffer, sizeof(buffer) - 1, &copied) != napi_ok) {
    return std::string();
  }
  return std::string(buffer, copied);
}

napi_value Version(napi_env env, napi_callback_info info) {
  napi_value result = nullptr;
  napi_create_string_utf8(env, ymesh_core_version(), NAPI_AUTO_LENGTH, &result);
  return result;
}

napi_value LoginStart(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  std::string authKey = argc > 1 && args[1] != nullptr ? GetUtf8(env, args[1]) : std::string();
  std::string hostname = argc > 2 && args[2] != nullptr ? GetUtf8(env, args[2]) : std::string();
  ymesh_login_start(dataDir.c_str(), authKey.empty() ? nullptr : authKey.c_str(),
                    hostname.empty() ? nullptr : hostname.c_str());
  return nullptr;
}

napi_value LoginStartTun(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  std::string authKey = argc > 1 && args[1] != nullptr ? GetUtf8(env, args[1]) : std::string();
  std::string hostname = argc > 2 && args[2] != nullptr ? GetUtf8(env, args[2]) : std::string();
  int32_t tunFd = -1;
  if (argc > 3 && args[3] != nullptr) {
    napi_get_value_int32(env, args[3], &tunFd);
  }
  ymesh_login_start_tun(dataDir.c_str(), authKey.empty() ? nullptr : authKey.c_str(),
                        hostname.empty() ? nullptr : hostname.c_str(), tunFd);
  return nullptr;
}

napi_value WarmStart(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  std::string hostname = argc > 1 && args[1] != nullptr ? GetUtf8(env, args[1]) : std::string();
  ymesh_warm_start(dataDir.c_str(), hostname.empty() ? nullptr : hostname.c_str());
  return nullptr;
}

napi_value AttachTun(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t tunFd = -1;
  if (argc > 0 && args[0] != nullptr) {
    napi_get_value_int32(env, args[0], &tunFd);
  }
  int32_t ok = ymesh_attach_tun(tunFd);
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value DetachTun(napi_env env, napi_callback_info info) {
  int32_t ok = ymesh_detach_tun();
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value ReadStatusFile(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  char *raw = ymesh_read_status_file(dataDir.c_str());
  napi_value result = nullptr;
  napi_create_string_utf8(env, raw != nullptr ? raw : "{}", NAPI_AUTO_LENGTH, &result);
  if (raw != nullptr) {
    ymesh_free_string(raw);
  }
  return result;
}

napi_value ClearStatusFile(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  ymesh_clear_status_file(dataDir.c_str());
  return nullptr;
}

napi_value BackupIdentity(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  int32_t ok = ymesh_backup_identity(dataDir.c_str());
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value RestoreIdentity(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  int32_t ok = ymesh_restore_identity(dataDir.c_str());
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value Status(napi_env env, napi_callback_info info) {
  char *raw = ymesh_status();
  napi_value result = nullptr;
  napi_create_string_utf8(env, raw != nullptr ? raw : "{}", NAPI_AUTO_LENGTH, &result);
  if (raw != nullptr) {
    ymesh_free_string(raw);
  }
  return result;
}

napi_value Stop(napi_env env, napi_callback_info info) {
  ymesh_stop();
  return nullptr;
}

napi_value Logout(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir = argc > 0 && args[0] != nullptr ? GetUtf8(env, args[0]) : std::string();
  ymesh_logout(dataDir.c_str());
  return nullptr;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"version", nullptr, Version, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"loginStart", nullptr, LoginStart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"loginStartTun", nullptr, LoginStartTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"warmStart", nullptr, WarmStart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"attachTun", nullptr, AttachTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"detachTun", nullptr, DetachTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"readStatusFile", nullptr, ReadStatusFile, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"clearStatusFile", nullptr, ClearStatusFile, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"backupIdentity", nullptr, BackupIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restoreIdentity", nullptr, RestoreIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"status", nullptr, Status, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"logout", nullptr, Logout, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

}  // namespace

static napi_module g_ymesh_module = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = Init,
  .nm_modname = "ymeshcore",
  .nm_priv = nullptr,
  .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterYMeshCoreModule(void) {
  napi_module_register(&g_ymesh_module);
}
