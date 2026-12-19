#!/bin/bash
# 构建 YMesh Rust 内核（鸿蒙 arm64）并放置到 NAPI 模块链接目录。
#
# 上游始终重置到固定 rev 后严格应用 rust-core/patches/*.patch：
# 修改上游行为时请先编辑 .upstream/tailscale-rs 并重新生成补丁文件（见 README），
# 本脚本不保留 .upstream 中的未记录修改。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UPSTREAM="$ROOT/.upstream/tailscale-rs"
REV="83331e53beee993a853ede9a4d6fd7184beea48a"
TOOLCHAIN="${YMESH_RUST_TOOLCHAIN:-1.98.1}"
SDK="${DEVECO_SDK_HOME:-/Applications/DevEco-Studio.app/Contents/sdk}"
NDK="$SDK/default/openharmony/native"

if [ ! -d "$UPSTREAM/.git" ]; then
  mkdir -p "$ROOT/.upstream"
  git clone https://github.com/tailscale/tailscale-rs "$UPSTREAM"
fi
CURRENT="$(git -C "$UPSTREAM" rev-parse HEAD 2>/dev/null || echo)"
if [ "$CURRENT" != "$REV" ]; then
  git -C "$UPSTREAM" fetch --depth 1 origin "$REV" >/dev/null 2>&1 || true
  git -C "$UPSTREAM" checkout -q --force "$REV" 2>/dev/null || git -C "$UPSTREAM" checkout -q "$REV"
fi
# 拒绝脏工作树混入产物：重置到固定 rev 再按补丁顺序严格应用（失败即中止）。
git -C "$UPSTREAM" reset --hard -q "$REV"
for patch in "$ROOT"/rust-core/patches/*.patch; do
  [ -e "$patch" ] || continue
  git -C "$UPSTREAM" apply --check "$patch"
  git -C "$UPSTREAM" apply "$patch"
done
export CC_aarch64_unknown_linux_ohos="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
export CXX_aarch64_unknown_linux_ohos="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang++"
export AR_aarch64_unknown_linux_ohos="$NDK/llvm/bin/llvm-ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
export CMAKE_aarch64_unknown_linux_ohos="$NDK/build-tools/cmake/bin/cmake"
export CMAKE_GENERATOR="${CMAKE_GENERATOR:-Ninja}"
export PATH="$NDK/build-tools/ninja:$NDK/build-tools/cmake/bin:$NDK/llvm/bin:$PATH"

(cd "$ROOT/rust-core" && cargo "+$TOOLCHAIN" build --release --locked --target aarch64-unknown-linux-ohos)

mkdir -p "$ROOT/entry/src/main/cpp/libs/arm64-v8a"
cp "$ROOT/rust-core/target/aarch64-unknown-linux-ohos/release/libymesh_core.a" \
   "$ROOT/entry/src/main/cpp/libs/arm64-v8a/libymesh_core.a"
echo "rust core built: $(ls -lh "$ROOT/entry/src/main/cpp/libs/arm64-v8a/libymesh_core.a")"
