#include <napi/native_api.h>

#include <string>

#include "ymesh_core.h"

namespace {

/** 两段式读取 UTF-8 字符串：先取真实长度再分配缓冲，避免固定 1024 字节静默截断。 */
std::string GetUtf8(napi_env env, napi_value value) {
  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
    return std::string();
  }
  if (length == 0) {
    return std::string();
  }
  std::string buffer(length + 1, '\0');
  size_t copied = 0;
  if (napi_get_value_string_utf8(env, value, &buffer[0], buffer.size(), &copied) != napi_ok) {
    return std::string();
  }
  buffer.resize(copied);
  return buffer;
}

std::string ArgString(napi_env env, size_t argc, napi_value* args, size_t index) {
  if (index >= argc || args[index] == nullptr) {
    return std::string();
  }
  return GetUtf8(env, args[index]);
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
  try {
    std::string dataDir = ArgString(env, argc, args, 0);
    std::string authKey = ArgString(env, argc, args, 1);
    std::string hostname = ArgString(env, argc, args, 2);
    ymesh_login_start(dataDir.c_str(), authKey.empty() ? nullptr : authKey.c_str(),
                      hostname.empty() ? nullptr : hostname.c_str());
  } catch (...) {
  }
  return nullptr;
}

napi_value WarmStart(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  try {
    std::string dataDir = ArgString(env, argc, args, 0);
    std::string hostname = ArgString(env, argc, args, 1);
    ymesh_warm_start(dataDir.c_str(), hostname.empty() ? nullptr : hostname.c_str());
  } catch (...) {
  }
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
  int32_t ok = 0;
  try {
    ok = ymesh_attach_tun(tunFd);
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value DetachTun(napi_env env, napi_callback_info info) {
  int32_t ok = 0;
  try {
    ok = ymesh_detach_tun();
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value ReadStatusFile(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dataDir;
  try {
    dataDir = ArgString(env, argc, args, 0);
  } catch (...) {
  }
  char *raw = nullptr;
  try {
    raw = ymesh_read_status_file(dataDir.c_str());
  } catch (...) {
    raw = nullptr;
  }
  napi_value result = nullptr;
  napi_create_string_utf8(env, raw != nullptr ? raw : "{}", NAPI_AUTO_LENGTH, &result);
  if (raw != nullptr) {
    ymesh_free_string(raw);
  }
  return result;
}

napi_value BackupIdentity(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t ok = 0;
  try {
    std::string dataDir = ArgString(env, argc, args, 0);
    ok = ymesh_backup_identity(dataDir.c_str());
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value RestoreIdentity(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t ok = 0;
  try {
    std::string dataDir = ArgString(env, argc, args, 0);
    ok = ymesh_restore_identity(dataDir.c_str());
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value Status(napi_env env, napi_callback_info info) {
  char *raw = nullptr;
  try {
    raw = ymesh_status();
  } catch (...) {
    raw = nullptr;
  }
  napi_value result = nullptr;
  napi_create_string_utf8(env, raw != nullptr ? raw : "{}", NAPI_AUTO_LENGTH, &result);
  if (raw != nullptr) {
    ymesh_free_string(raw);
  }
  return result;
}

napi_value RefreshNow(napi_env env, napi_callback_info info) {
  int32_t ok = 0;
  try {
    ok = ymesh_refresh_now();
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value Stop(napi_env env, napi_callback_info info) {
  try {
    ymesh_stop();
  } catch (...) {
  }
  return nullptr;
}

napi_value StopAndWait(napi_env env, napi_callback_info info) {
  int32_t ok = 0;
  try {
    ok = ymesh_stop_and_wait();
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

napi_value Logout(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  try {
    std::string dataDir = ArgString(env, argc, args, 0);
    ymesh_logout(dataDir.c_str());
  } catch (...) {
  }
  return nullptr;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"version", nullptr, Version, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"loginStart", nullptr, LoginStart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"warmStart", nullptr, WarmStart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"attachTun", nullptr, AttachTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"detachTun", nullptr, DetachTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"readStatusFile", nullptr, ReadStatusFile, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"backupIdentity", nullptr, BackupIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restoreIdentity", nullptr, RestoreIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"status", nullptr, Status, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"refreshNow", nullptr, RefreshNow, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"stopAndWait", nullptr, StopAndWait, nullptr, nullptr, nullptr, napi_default, nullptr},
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
