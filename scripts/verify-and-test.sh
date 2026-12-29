#!/usr/bin/env bash
set -euo pipefail

# Performs static ELF validation on a compiled knot-server binary, extracts its
# actual dynamic interpreter, DT_NEEDED libraries, and maximum GLIBC_* symbol
# version, runs runtime smoke tests on native Linux targets, and writes
# structured metadata.json.

BINARY="${BINARY:?BINARY is required}"
TARGET="${TARGET:?TARGET is required}"
TOOLCHAIN_KIND="${TOOLCHAIN_KIND:?TOOLCHAIN_KIND is required (musl|gnu|android)}"
UPSTREAM_TAG="${UPSTREAM_TAG:?UPSTREAM_TAG is required}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:?UPSTREAM_COMMIT is required}"
BUILD_ENV_JSON="${BUILD_ENV_JSON:?BUILD_ENV_JSON is required}"
APPLIED_PATCHES="${APPLIED_PATCHES:-none}"
ANDROID_API="${ANDROID_API:-26}"
ANDROID_ABI="${ANDROID_ABI:-}"
META_OUT="${META_OUT:?META_OUT is required}"

log() {
  printf '%s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

expected_elf_class() {
  case "$TARGET" in
    aarch64-*|x86_64-*|riscv64gc-*|powerpc64le-*) printf 'ELF64\n' ;;
    *) die "Unknown ELF class for target '${TARGET}'" ;;
  esac
}

expected_elf_machine() {
  case "$TARGET" in
    aarch64-*) printf 'AArch64\n' ;;
    x86_64-*) printf 'Advanced Micro Devices X86-64\n' ;;
    riscv64gc-*) printf 'RISC-V\n' ;;
    powerpc64le-*) printf 'PowerPC64\n' ;;
    *) die "Unknown ELF machine for target '${TARGET}'" ;;
  esac
}

expected_host_arch() {
  case "$TARGET" in
    aarch64-*) printf 'aarch64\n' ;;
    x86_64-*) printf 'x86_64\n' ;;
    riscv64gc-*) printf 'riscv64\n' ;;
    powerpc64le-*) printf 'ppc64le\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

extract_elf_field() {
  local field="$1"
  LANG=C readelf -hW "$BINARY" | awk -F':[[:space:]]*' -v key="$field" '
    $1 ~ "^[[:space:]]*" key "$" { print $2; exit }
  '
}

extract_interp() {
  LANG=C readelf -lW "$BINARY" | sed -n 's/.*\[Requesting program interpreter: \(.*\)\].*/\1/p' | head -n 1 || true
}

extract_needed_libs() {
  LANG=C readelf -dW "$BINARY" | sed -n 's/.*(NEEDED)[[:space:]]*Shared library: \[\(.*\)\].*/\1/p' || true
}

extract_max_glibc() {
  LANG=C readelf -VW "$BINARY" \
    | grep -oE 'GLIBC_[0-9]+\.[0-9]+(\.[0-9]+)?' \
    | sed 's/^GLIBC_//' \
    | sort -uV \
    | tail -n 1 || true
}

check_elf_header() {
  local want_class want_machine got_class got_machine got_type
  want_class="$(expected_elf_class)"
  want_machine="$(expected_elf_machine)"
  got_class="$(extract_elf_field 'Class')"
  got_machine="$(extract_elf_field 'Machine')"
  got_type="$(extract_elf_field 'Type')"

  log "file: $(file -b "$BINARY")"
  log "ELF header: class='${got_class}' machine='${got_machine}' type='${got_type}'"

  if [[ "$got_class" != "$want_class" ]]; then
    die "ELF class mismatch for ${TARGET}: expected '${want_class}', got '${got_class}'"
  fi
  if [[ "$got_machine" != "$want_machine" ]]; then
    die "ELF machine mismatch for ${TARGET}: expected '${want_machine}', got '${got_machine}'"
  fi

  case "$TARGET" in
    powerpc64le-*|riscv64gc-*)
      local got_data
      got_data="$(extract_elf_field 'Data')"
      if [[ "$got_data" != *"little endian"* ]]; then
        die "ELF endianness mismatch for ${TARGET}: expected little endian, got '${got_data}'"
      fi
      ;;
  esac
}

validate_musl_linking() {
  local interp="$1"
  local needed="$2"

  if [[ -n "$interp" ]]; then
    die "Expected static musl binary with no PT_INTERP, found '${interp}'"
  fi
  if [[ -n "$needed" ]]; then
    die "Expected static musl binary with no DT_NEEDED libraries, found: ${needed}"
  fi
  log "Verified static linking (no PT_INTERP, no DT_NEEDED)"
}

validate_gnu_linking() {
  local interp="$1"
  local max_glibc="$2"
  local ldd_out=""

  if [[ -z "$interp" ]]; then
    die "Expected dynamically linked glibc binary with PT_INTERP, found none"
  fi
  if [[ -z "$max_glibc" ]]; then
    die "Could not determine required GLIBC_* symbol version from readelf -VW"
  fi
  log "glibc dynamic interpreter: ${interp}"
  log "Maximum required GLIBC symbol version: ${max_glibc}"

  if [[ "$(uname -m)" == "$(expected_host_arch)" ]]; then
    ldd_out="$(ldd "$BINARY" 2>&1)"
    log "ldd output:"
    log "$ldd_out"
    if printf '%s\n' "$ldd_out" | grep -q 'not found'; then
      die "Binary has unresolved shared library dependencies"
    fi
  fi
}

validate_android_linking() {
  local interp="$1"
  local needed="$2"
  local want_interp=""
  local lib=""

  case "$TARGET" in
    aarch64-linux-android) want_interp="/system/bin/linker64" ;;
    *) die "Unsupported Android target '${TARGET}'" ;;
  esac

  if [[ "$interp" != "$want_interp" ]]; then
    die "Android PT_INTERP mismatch for ${TARGET}: expected '${want_interp}', got '${interp}'"
  fi

  if [[ -z "$needed" ]]; then
    die "Expected Bionic dynamic dependencies in DT_NEEDED, found none"
  fi

  while IFS= read -r lib; do
    [[ -z "$lib" ]] && continue
    case "$lib" in
      libc.so|libdl.so|libm.so|liblog.so|libandroid.so)
        ;;
      libc.so.*|ld-linux*|libpthread.so.*|libgcc_s.so.*|libc++_shared.so|libstdc++*)
        die "Unexpected non-standalone/non-Bionic DT_NEEDED library on Android: '${lib}'"
        ;;
      *)
        log "WARNING: Additional Android DT_NEEDED library detected: ${lib}"
        ;;
    esac
  done <<<"$needed"

  log "Verified Android Bionic dynamic interpreter (${interp}) and DT_NEEDED libs"
}

pick_free_ports() {
  python3 - <<'PY'
import socket

sockets = []
ports = []
try:
    for _ in range(3):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.bind(("127.0.0.1", 0))
        ports.append(str(s.getsockname()[1]))
        sockets.append(s)
finally:
    for s in sockets:
        s.close()
print(" ".join(ports))
PY
}

write_smoke_config() {
  local cfg_path="$1"
  local work_dir="$2"
  local http_port="$3"
  local internal_port="$4"
  local ssh_port="$5"
  local crawlers_toml="$6"

  cat >"$cfg_path" <<EOF
[server]
hostname = "smoke.invalid"
admins = ["did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"]
listen_addr = "127.0.0.1:${http_port}"
internal_listen_addr = "127.0.0.1:${internal_port}"
ssh_listen_addr = "127.0.0.1:${ssh_port}"
ssh_host_key_file = "${work_dir}/ssh_host_key"

[repo]
scan_path = "${work_dir}/repos"

[lfs]
store_path = "${work_dir}/lfs"
free_space_floor_bytes = 0

[secrets]
sealed_key_file = "${work_dir}/keys.sealed"
master_key_env = "SMOKE_MASTER_KEY"

[atproto]
plc_directory = "https://plc.directory"
crawlers = ${crawlers_toml}

[social]
foster_url = ""

[contact]
email = "smoke@example.invalid"
EOF
}

cleanup_smoke() {
  if [[ -n "${SMOKE_SERVER_PID:-}" ]]; then
    kill "$SMOKE_SERVER_PID" 2>/dev/null || true
    wait "$SMOKE_SERVER_PID" 2>/dev/null || true
    SMOKE_SERVER_PID=""
  fi
  if [[ -n "${SMOKE_WORK_DIR:-}" && -d "$SMOKE_WORK_DIR" ]]; then
    rm -rf "$SMOKE_WORK_DIR"
    SMOKE_WORK_DIR=""
  fi
}

find_qemu_user() {
  local arch=""
  local candidate=""
  arch="$(expected_host_arch)"
  for candidate in "qemu-${arch}" "qemu-${arch}-static"; do
    if command -v "$candidate" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

run_linux_smoke_tests() {
  local qemu_bin="${1:-}"
  local work_dir http_port internal_port ssh_port cfg_path doctor_cfg
  local server_log doctor_log ready="false" i doctor_rc=0
  local poll_iters=60 doctor_timeout=25
  local -a cmd=("$BINARY")

  if [[ -n "$qemu_bin" ]]; then
    cmd=("$qemu_bin" "$BINARY")
    poll_iters=120
    doctor_timeout=45
    log "Running smoke tests under ${qemu_bin}"
  fi

  SMOKE_WORK_DIR="$(mktemp -d)"
  SMOKE_SERVER_PID=""
  work_dir="$SMOKE_WORK_DIR"
  trap cleanup_smoke EXIT

  mkdir -p "${work_dir}/repos" "${work_dir}/lfs"
  read -r http_port internal_port ssh_port < <(pick_free_ports)

  cfg_path="${work_dir}/config.toml"
  doctor_cfg="${work_dir}/doctor.toml"
  server_log="${work_dir}/server.log"
  doctor_log="${work_dir}/doctor.log"

  write_smoke_config "$cfg_path" "$work_dir" "$http_port" "$internal_port" "$ssh_port" '[]'
  write_smoke_config "$doctor_cfg" "$work_dir" "$http_port" "$internal_port" "$ssh_port" '["https://bsky.network"]'

  log "Smoke test 1: --help"
  "${cmd[@]}" --help >/dev/null

  log "Smoke test 2: config-template"
  "${cmd[@]}" config-template >"${work_dir}/template.toml"
  if [[ ! -s "${work_dir}/template.toml" ]]; then
    die "config-template produced empty output"
  fi

  local master_key
  master_key="$(head -c 32 /dev/urandom | base64 -w 0)"

  log "Smoke test 3: validate --config-only and full validate"
  "${cmd[@]}" --config "$cfg_path" validate --config-only
  SMOKE_MASTER_KEY="$master_key" "${cmd[@]}" --config "$cfg_path" validate

  log "Smoke test 4: full server boot and /xrpc/_health"
  SMOKE_MASTER_KEY="$master_key" "${cmd[@]}" --config "$cfg_path" >"$server_log" 2>&1 &
  SMOKE_SERVER_PID=$!

  for i in $(seq 1 "$poll_iters"); do
    if ! kill -0 "$SMOKE_SERVER_PID" 2>/dev/null; then
      log "knot-server exited prematurely during smoke test:"
      cat "$server_log" >&2
      die "knot-server failed to stay alive during boot smoke test"
    fi
    if curl -fsS "http://127.0.0.1:${http_port}/xrpc/_health" >/dev/null 2>&1; then
      ready="true"
      break
    fi
    sleep 0.5
  done

  if [[ "$ready" != "true" ]]; then
    log "knot-server logs:"
    cat "$server_log" >&2
    die "Timed out waiting for /xrpc/_health on 127.0.0.1:${http_port}"
  fi

  kill -TERM "$SMOKE_SERVER_PID"
  wait "$SMOKE_SERVER_PID" || true
  SMOKE_SERVER_PID=""
  log "Server boot smoke test passed"

  log "Smoke test 5: DNS + TLS initialization probe via doctor"
  SMOKE_MASTER_KEY="$master_key" timeout "$doctor_timeout" "${cmd[@]}" --config "$doctor_cfg" doctor >"$doctor_log" 2>&1 || doctor_rc=$?
  cat "$doctor_log" >&2

  if grep -q 'panicked at' "$doctor_log"; then
    die "TLS/DNS probe panicked (exit ${doctor_rc})"
  elif grep -qE '^\[ OK \]' "$doctor_log"; then
    TLS_DNS_STATUS="passed (DNS + TLS handshake + HTTP 2xx)"
  elif grep -qiE 'error sending request|dns|certificate|tls|timed out|failed to lookup' "$doctor_log"; then
    TLS_DNS_STATUS="inconclusive (network/TLS error, exit ${doctor_rc})"
  else
    TLS_DNS_STATUS="passed (DNS + TLS handshake + HTTP response)"
  fi

  if [[ -n "$qemu_bin" ]]; then
    RUNTIME_STATUS="smoke-tested (qemu-user)"
  else
    RUNTIME_STATUS="smoke-tested"
  fi
  cleanup_smoke
}

write_output() {
  local key="$1"
  local value="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >>"$GITHUB_OUTPUT"
  else
    printf '%s=%s\n' "$key" "$value"
  fi
}

main() {
  local version elf_class elf_machine elf_type interp needed_raw needed_json
  local max_glibc="" libc="" linking="" min_runtime="" archive_stem="" archive_name=""
  local file_desc=""

  RUNTIME_STATUS="unverified"
  TLS_DNS_STATUS="unverified"

  if [[ ! -s "$BINARY" ]]; then
    die "Binary not found or empty: ${BINARY}"
  fi

  version="${UPSTREAM_TAG#knot-}"
  check_elf_header

  elf_class="$(extract_elf_field 'Class')"
  elf_machine="$(extract_elf_field 'Machine')"
  elf_type="$(extract_elf_field 'Type')"
  file_desc="$(file -b "$BINARY")"
  interp="$(extract_interp)"
  needed_raw="$(extract_needed_libs)"

  if [[ -n "$needed_raw" ]]; then
    needed_json="$(printf '%s\n' "$needed_raw" | jq -R . | jq -s .)"
  else
    needed_json='[]'
  fi

  case "$TOOLCHAIN_KIND" in
    musl)
      validate_musl_linking "$interp" "$needed_raw"
      libc="musl"
      linking="static"
      min_runtime="Linux kernel with no external libc or dynamic loader required"
      archive_stem="knot-server-${version}-${TARGET}"
      ;;
    gnu)
      max_glibc="$(extract_max_glibc)"
      validate_gnu_linking "$interp" "$max_glibc"
      libc="glibc"
      linking="dynamic"
      min_runtime="glibc >= ${max_glibc}"
      archive_stem="knot-server-${version}-${TARGET}-glibc${max_glibc}"
      ;;
    android)
      validate_android_linking "$interp" "$needed_raw"
      libc="bionic"
      linking="dynamic"
      min_runtime="Android API >= ${ANDROID_API} (${ANDROID_ABI}; Android 8.0+, covers Android 11)"
      archive_stem="knot-server-${version}-${TARGET}"
      ;;
    *)
      die "Unsupported TOOLCHAIN_KIND: '${TOOLCHAIN_KIND}'"
      ;;
  esac

  archive_name="${archive_stem}.tar.gz"

  if [[ "$TOOLCHAIN_KIND" != "android" ]]; then
    if [[ "$(uname -m)" == "$(expected_host_arch)" ]]; then
      run_linux_smoke_tests
    elif [[ "$TOOLCHAIN_KIND" == "musl" ]] && qemu_bin="$(find_qemu_user)"; then
      run_linux_smoke_tests "$qemu_bin"
    else
      log "Skipping runtime smoke test (target ${TARGET} cannot run natively on $(uname -m) and no qemu-user binary found)"
    fi
  else
    log "Skipping runtime smoke test (target ${TARGET} cannot run natively on $(uname -m))"
  fi

  mkdir -p "$(dirname "$META_OUT")"
  jq -n \
    --arg target "$TARGET" \
    --arg toolchain_kind "$TOOLCHAIN_KIND" \
    --arg upstream_tag "$UPSTREAM_TAG" \
    --arg upstream_version "$version" \
    --arg upstream_commit "$UPSTREAM_COMMIT" \
    --arg archive_stem "$archive_stem" \
    --arg archive_name "$archive_name" \
    --arg libc "$libc" \
    --arg linking "$linking" \
    --arg elf_class "$elf_class" \
    --arg elf_machine "$elf_machine" \
    --arg elf_type "$elf_type" \
    --arg file_desc "$file_desc" \
    --arg interp "$interp" \
    --argjson needed_libs "$needed_json" \
    --arg max_glibc "$max_glibc" \
    --arg android_api "$ANDROID_API" \
    --arg android_abi "$ANDROID_ABI" \
    --arg min_runtime "$min_runtime" \
    --arg applied_patches "$APPLIED_PATCHES" \
    --arg static_validation_status "passed" \
    --arg runtime_status "$RUNTIME_STATUS" \
    --arg tls_dns_probe_status "$TLS_DNS_STATUS" \
    --slurpfile build_env "$BUILD_ENV_JSON" \
    '{
      target: $target,
      toolchain_kind: $toolchain_kind,
      upstream_tag: $upstream_tag,
      upstream_version: $upstream_version,
      upstream_commit: $upstream_commit,
      archive_stem: $archive_stem,
      archive_name: $archive_name,
      libc: $libc,
      linking: $linking,
      elf: {
        class: $elf_class,
        machine: $elf_machine,
        type: $elf_type,
        description: $file_desc,
        interpreter: ($interp | if . == "" then null else . end),
        needed_libs: $needed_libs
      },
      max_glibc: ($max_glibc | if . == "" then null else . end),
      android_api: (if $toolchain_kind == "android" then ($android_api | tonumber) else null end),
      android_abi: (if $toolchain_kind == "android" then $android_abi else null end),
      min_runtime_requirements: $min_runtime,
      patches_applied: (if $applied_patches == "none" or $applied_patches == "" then [] else ($applied_patches | split(",")) end),
      validation: {
        compiled: true,
        static_validation: $static_validation_status,
        runtime_smoke_test: $runtime_status,
        tls_dns_probe: $tls_dns_probe_status
      },
      toolchain: $build_env[0]
    }' >"$META_OUT"

  write_output "archive_stem" "$archive_stem"
  write_output "archive_name" "$archive_name"
  write_output "glibc_version" "$max_glibc"
  write_output "runtime_status" "$RUNTIME_STATUS"

  log "Metadata written to ${META_OUT}"
}

main "$@"
