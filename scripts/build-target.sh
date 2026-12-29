#!/usr/bin/env bash
set -euo pipefail

# Builds knot-server for a single target using the toolchain strategy matching
# that target's libc/platform, and records exact compiler/tool versions.

UPSTREAM_DIR="${UPSTREAM_DIR:-upstream}"
TARGET="${TARGET:?TARGET is required}"
TOOLCHAIN_KIND="${TOOLCHAIN_KIND:?TOOLCHAIN_KIND is required (musl|gnu|android)}"
ANDROID_ABI="${ANDROID_ABI:-}"
ANDROID_API="${ANDROID_API:-26}"
OUT_DIR="${OUT_DIR:-out}"

log() {
  printf '%s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "Required command not found: $1"
  fi
}

build_musl() {
  require_cmd cargo
  require_cmd cargo-zigbuild
  require_cmd zig
  log "Building ${TARGET} (static musl) with cargo-zigbuild"
  (
    cd "$UPSTREAM_DIR"
    cargo zigbuild --locked --release \
      --target "$TARGET" \
      --package knot-server
  )
}

build_gnu() {
  require_cmd cargo
  log "Building ${TARGET} (dynamic glibc, host runner toolchain) with cargo"
  (
    cd "$UPSTREAM_DIR"
    cargo build --locked --release \
      --target "$TARGET" \
      --package knot-server
  )
}

build_android() {
  require_cmd cargo
  require_cmd cargo-ndk
  require_cmd cmake
  if [[ -z "$ANDROID_ABI" ]]; then
    die "ANDROID_ABI is required for android builds"
  fi
  if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
    die "ANDROID_NDK_HOME must be set for android builds"
  fi

  # tikv-jemalloc-sys emits cargo:rustc-link-lib=gcc on all Android targets,
  # while Android NDK r23+ removed libgcc in favor of LLVM's libunwind.
  # Redirect -lgcc via a scoped linker script without mutating the NDK or Cargo.lock.
  local shim_dir rustflags_var existing_flags
  shim_dir="$(cd "$OUT_DIR" && pwd)/android-libgcc-shim"
  mkdir -p "$shim_dir"
  printf 'INPUT(-lunwind)\n' >"${shim_dir}/libgcc.a"

  rustflags_var="CARGO_TARGET_$(printf '%s' "$TARGET" | tr '[:lower:]-' '[:upper:]_')_RUSTFLAGS"
  existing_flags="${!rustflags_var:-}"
  export "$rustflags_var"="${existing_flags:+${existing_flags} }-L native=${shim_dir}"
  export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"

  log "Building ${TARGET} (ABI=${ANDROID_ABI}, API=${ANDROID_API}) with cargo-ndk"
  (
    cd "$UPSTREAM_DIR"
    cargo ndk \
      --target "$ANDROID_ABI" \
      --platform "$ANDROID_API" \
      build --locked --release \
      --package knot-server
  )
}

read_ndk_revision() {
  local ndk_home="${ANDROID_NDK_HOME:-}"
  if [[ -n "$ndk_home" && -f "${ndk_home}/source.properties" ]]; then
    awk -F'= *' '/^Pkg\.Revision/{print $2; exit}' "${ndk_home}/source.properties"
  else
    printf ''
  fi
}

record_toolchain_versions() {
  local rustc_ver cargo_ver zig_ver zigbuild_ver ndk_ver ndk_rev cmake_ver cc_ver host_glibc os_pretty

  rustc_ver="$(rustc --version)"
  cargo_ver="$(cargo --version)"
  zig_ver="$(command -v zig >/dev/null 2>&1 && zig version || true)"
  zigbuild_ver="$(command -v cargo-zigbuild >/dev/null 2>&1 && cargo-zigbuild --version || true)"
  ndk_ver="$(command -v cargo-ndk >/dev/null 2>&1 && cargo-ndk --version || true)"
  ndk_rev="$(read_ndk_revision)"
  cmake_ver="$(command -v cmake >/dev/null 2>&1 && cmake --version | head -n 1 || true)"
  cc_ver="$(command -v cc >/dev/null 2>&1 && cc --version | head -n 1 || true)"
  host_glibc="$(ldd --version 2>&1 | head -n 1 || true)"
  os_pretty="$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || uname -sr)"

  jq -n \
    --arg target "$TARGET" \
    --arg toolchain_kind "$TOOLCHAIN_KIND" \
    --arg rustc "$rustc_ver" \
    --arg cargo "$cargo_ver" \
    --arg zig "$zig_ver" \
    --arg cargo_zigbuild "$zigbuild_ver" \
    --arg cargo_ndk "$ndk_ver" \
    --arg android_ndk_revision "$ndk_rev" \
    --arg android_api "${ANDROID_API}" \
    --arg android_abi "${ANDROID_ABI}" \
    --arg cmake "$cmake_ver" \
    --arg host_cc "$cc_ver" \
    --arg host_glibc "$host_glibc" \
    --arg host_os "$os_pretty" \
    --arg runner_arch "$(uname -m)" \
    '{
      target: $target,
      toolchain_kind: $toolchain_kind,
      rustc: $rustc,
      cargo: $cargo,
      zig: ($zig | if . == "" then null else . end),
      cargo_zigbuild: ($cargo_zigbuild | if . == "" then null else . end),
      cargo_ndk: ($cargo_ndk | if . == "" then null else . end),
      android_ndk_revision: ($android_ndk_revision | if . == "" then null else . end),
      android_api: (if $toolchain_kind == "android" then ($android_api | tonumber) else null end),
      android_abi: (if $toolchain_kind == "android" then $android_abi else null end),
      cmake: ($cmake | if . == "" then null else . end),
      host_cc: ($host_cc | if . == "" then null else . end),
      host_glibc: ($host_glibc | if . == "" then null else . end),
      host_os: $host_os,
      runner_arch: $runner_arch
    }' >"${OUT_DIR}/build-env.json"
}

main() {
  local built_bin=""

  mkdir -p "$OUT_DIR"

  case "$TOOLCHAIN_KIND" in
    musl) build_musl ;;
    gnu) build_gnu ;;
    android) build_android ;;
    *) die "Unsupported TOOLCHAIN_KIND: '${TOOLCHAIN_KIND}'" ;;
  esac

  built_bin="${UPSTREAM_DIR}/target/${TARGET}/release/knot-server"
  if [[ ! -s "$built_bin" ]]; then
    die "Expected compiled binary missing or empty: ${built_bin}"
  fi

  cp "$built_bin" "${OUT_DIR}/knot-server"
  chmod 0755 "${OUT_DIR}/knot-server"
  record_toolchain_versions

  log "Compiled binary saved to ${OUT_DIR}/knot-server"
}

main "$@"
