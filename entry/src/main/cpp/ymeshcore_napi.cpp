#include <napi/native_api.h>

#include <string>
#include <functional>
#include <utility>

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
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t tunFd = -1;
  if (argc > 0 && args[0] != nullptr) {
    napi_get_value_int32(env, args[0], &tunFd);
  }
  std::string session;
  int32_t ok = 0;
  try {
    session = ArgString(env, argc, args, 1);
    ok = ymesh_attach_tun(tunFd, session.empty() ? nullptr : session.c_str());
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

template<char *(*Read)(const char *)>
napi_value ReadJson(napi_env env, napi_callback_info info) {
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
    raw = Read(dataDir.c_str());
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
  int32_t ok = 0;
  try {
    std::string dataDir = ArgString(env, argc, args, 0);
    ok = ymesh_logout(dataDir.c_str());
  } catch (...) {
    ok = 0;
  }
  napi_value result = nullptr;
  napi_create_int32(env, ok, &result);
  return result;
}

struct AsyncData {
  napi_deferred deferred;
  napi_async_work work;
  int32_t result;
  std::function<int32_t()> run;
};

void Execute(napi_env, void* data) {
  auto* state = static_cast<AsyncData*>(data);
  try {
    state->result = state->run();
  } catch (...) {
    state->result = 0;
  }
}

void Complete(napi_env env, napi_status status, void* data) {
  auto* state = static_cast<AsyncData*>(data);
  napi_value value = nullptr;
  napi_create_int32(env, status == napi_ok ? state->result : 0, &value);
  napi_resolve_deferred(env, state->deferred, value);
  if (state->work) napi_delete_async_work(env, state->work);
  delete state;
}

napi_value Queue(napi_env env, std::function<int32_t()> run) {
  napi_value promise = nullptr;
  napi_deferred deferred = nullptr;
  if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
    napi_throw_error(env, nullptr, "native promise unavailable");
    return nullptr;
  }
  auto* state = new AsyncData{deferred, nullptr, 0, std::move(run)};
  napi_value name = nullptr;
  if (napi_create_string_utf8(env, "ymeshCore", NAPI_AUTO_LENGTH, &name) != napi_ok ||
      napi_create_async_work(env, nullptr, name, Execute, Complete, state, &state->work) != napi_ok ||
      napi_queue_async_work(env, state->work) != napi_ok) {
    Complete(env, napi_generic_failure, state);
  }
  return promise;
}

napi_value StopAndWaitAsync(napi_env env, napi_callback_info) {
  return Queue(env, ymesh_stop_and_wait);
}

napi_value DetachTunAsync(napi_env env, napi_callback_info) {
  return Queue(env, ymesh_detach_tun);
}

napi_value AttachTunAsync(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t fd = -1;
  if (argc > 0) napi_get_value_int32(env, args[0], &fd);
  auto session = ArgString(env, argc, args, 1);
  return Queue(env, [fd, session]() { return ymesh_attach_tun(fd, session.c_str()); });
}

template<bool Login>
napi_value StartAsync(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  auto dir = ArgString(env, argc, args, 0);
  auto key = Login ? ArgString(env, argc, args, 1) : std::string();
  auto host = ArgString(env, argc, args, Login ? 2 : 1);
  return Queue(env, [dir, key, host]() {
    auto name = host.empty() ? nullptr : host.c_str();
    if (Login) ymesh_login_start(dir.c_str(), key.empty() ? nullptr : key.c_str(), name);
    else ymesh_warm_start(dir.c_str(), name);
    return 1;
  });
}

std::string ArgDir(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  std::string dir;
  try {
    dir = ArgString(env, argc, args, 0);
  } catch (...) {
  }
  return dir;
}

napi_value RunDirAsync(napi_env env, napi_callback_info info, int32_t (*fn)(const char*)) {
  auto dir = ArgDir(env, info);
  return Queue(env, [dir, fn]() { return fn(dir.c_str()); });
}

napi_value BackupIdentityAsync(napi_env env, napi_callback_info info) {
  return RunDirAsync(env, info, ymesh_backup_identity);
}

napi_value RestoreIdentityAsync(napi_env env, napi_callback_info info) {
  return RunDirAsync(env, info, ymesh_restore_identity);
}

napi_value LogoutAsync(napi_env env, napi_callback_info info) {
  return RunDirAsync(env, info, ymesh_logout);
}

napi_value ForgetIdentityAsync(napi_env env, napi_callback_info info) {
  return RunDirAsync(env, info, ymesh_forget_identity);
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"identityStatus", nullptr, ReadJson<ymesh_identity_status>, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"loginStartAsync", nullptr, StartAsync<true>, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"warmStartAsync", nullptr, StartAsync<false>, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"detachTunAsync", nullptr, DetachTunAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"attachTunAsync", nullptr, AttachTunAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"version", nullptr, Version, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"loginStart", nullptr, LoginStart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"warmStart", nullptr, WarmStart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"attachTun", nullptr, AttachTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"detachTun", nullptr, DetachTun, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"readStatusFile", nullptr, ReadJson<ymesh_read_status_file>, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"backupIdentity", nullptr, BackupIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restoreIdentity", nullptr, RestoreIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"status", nullptr, Status, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"refreshNow", nullptr, RefreshNow, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"stopAndWait", nullptr, StopAndWait, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"stopAndWaitAsync", nullptr, StopAndWaitAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"logout", nullptr, Logout, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"backupIdentityAsync", nullptr, BackupIdentityAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restoreIdentityAsync", nullptr, RestoreIdentityAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"logoutAsync", nullptr, LogoutAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"forgetIdentityAsync", nullptr, ForgetIdentityAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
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
