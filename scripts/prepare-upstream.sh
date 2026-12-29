#!/usr/bin/env bash
set -euo pipefail

# Checks out an exact upstream commit for a Knot tag, verifies HEAD matches the
# resolved commit SHA, reads upstream Rust toolchain metadata, and applies
# target-specific compatibility patches (Android only).

UPSTREAM_REPO="${UPSTREAM_REPO:-https://tangled.org/tangled.org/core}"
UPSTREAM_TAG="${UPSTREAM_TAG:?UPSTREAM_TAG is required}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:?UPSTREAM_COMMIT is required}"
TARGET="${TARGET:-}"
PATCHES_DIR="${PATCHES_DIR:-patches}"
DEST_DIR="${DEST_DIR:-upstream}"
TAG_REGEX='^knot-v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'

log() {
  printf '%s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

validate_inputs() {
  if [[ ! "$UPSTREAM_TAG" =~ $TAG_REGEX ]]; then
    die "Invalid UPSTREAM_TAG: '${UPSTREAM_TAG}'"
  fi
  if [[ ! "$UPSTREAM_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    die "Invalid UPSTREAM_COMMIT: '${UPSTREAM_COMMIT}'"
  fi
}

checkout_exact_commit() {
  local actual_head=""

  rm -rf "$DEST_DIR"
  mkdir -p "$DEST_DIR"
  git -C "$DEST_DIR" init --quiet
  git -C "$DEST_DIR" remote add origin "$UPSTREAM_REPO"

  log "Fetching ${UPSTREAM_TAG} (${UPSTREAM_COMMIT}) from ${UPSTREAM_REPO}"
  git -C "$DEST_DIR" fetch --depth 1 --no-tags origin "refs/tags/${UPSTREAM_TAG}"
  git -C "$DEST_DIR" checkout --quiet --detach FETCH_HEAD

  actual_head="$(git -C "$DEST_DIR" rev-parse HEAD)"
  if [[ "$actual_head" != "$UPSTREAM_COMMIT" ]]; then
    log "Tag ref pointed to ${actual_head}; fetching exact commit ${UPSTREAM_COMMIT}"
    git -C "$DEST_DIR" fetch --depth 1 --no-tags origin "$UPSTREAM_COMMIT"
    git -C "$DEST_DIR" checkout --quiet --detach "$UPSTREAM_COMMIT"
    actual_head="$(git -C "$DEST_DIR" rev-parse HEAD)"
  fi

  if [[ "$actual_head" != "$UPSTREAM_COMMIT" ]]; then
    die "Checked-out commit '${actual_head}' does not match expected '${UPSTREAM_COMMIT}'"
  fi
  log "Verified upstream HEAD: ${actual_head}"
}

read_toml_field() {
  local file_path="$1"
  local dotted_key="$2"
  python3 - "$file_path" "$dotted_key" <<'PY'
import sys
import tomllib

path, key = sys.argv[1], sys.argv[2]
with open(path, "rb") as handle:
    data = tomllib.load(handle)

node = data
for part in key.split("."):
    node = node[part]
print(node)
PY
}

select_android_patch() {
  local suffix="$1"
  local exact="${PATCHES_DIR}/${UPSTREAM_TAG}-android-${suffix}.patch"
  if [[ -f "$exact" ]]; then
    printf '%s\n' "$exact"
    return 0
  fi

  python3 - "$PATCHES_DIR" "$suffix" <<'PY'
import os
import re
import sys

patches_dir, suffix = sys.argv[1], sys.argv[2]
if not os.path.isdir(patches_dir):
    sys.exit(0)

pat = re.compile(
    rf"^knot-v(?P<major>\d+)\.(?P<minor>\d+)\.(?P<patch>\d+)-android-{re.escape(suffix)}\.patch$"
)
matches = []
for name in os.listdir(patches_dir):
    m = pat.match(name)
    if m:
        key = (int(m.group("major")), int(m.group("minor")), int(m.group("patch")))
        matches.append((key, os.path.join(patches_dir, name)))

if matches:
    matches.sort(key=lambda item: item[0])
    print(matches[-1][1])
PY
}

apply_single_patch() {
  local patch_file="$1"
  local required="$2"
  local patch_name
  patch_name="$(basename "$patch_file")"

  if git -C "$DEST_DIR" apply --check "$patch_file"; then
    git -C "$DEST_DIR" apply "$patch_file"
    log "Applied patch: ${patch_name}"
    printf '%s\n' "$patch_name"
    return 0
  fi

  if [[ "$required" == "true" ]]; then
    die "Required patch '${patch_name}' failed to apply to ${UPSTREAM_TAG}. Review and update patches/ before publishing Android builds."
  fi
  log "WARNING: Optional patch '${patch_name}' did not apply cleanly to ${UPSTREAM_TAG}; skipping."
  return 1
}

apply_target_patches() {
  local applied=()
  local tls_patch dns_patch name

  case "$TARGET" in
    aarch64-linux-android|armv7-linux-androideabi)
      tls_patch="$(select_android_patch "tls")"
      if [[ -z "$tls_patch" ]]; then
        die "No Android TLS patch found in '${PATCHES_DIR}'"
      fi
      name="$(apply_single_patch "$tls_patch" "true")"
      applied+=("$name")

      dns_patch="$(select_android_patch "dns")"
      if [[ -n "$dns_patch" ]]; then
        if name="$(apply_single_patch "$dns_patch" "false")"; then
          applied+=("$name")
        fi
      fi
      ;;
    *)
      log "No patches applied for target '${TARGET:-none}' (pure upstream source)"
      ;;
  esac

  if [[ ${#applied[@]} -gt 0 ]]; then
    local IFS=','
    printf '%s\n' "${applied[*]}"
  else
    printf 'none\n'
  fi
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
  local rust_channel crate_version applied_patches

  validate_inputs
  checkout_exact_commit

  rust_channel="$(read_toml_field "${DEST_DIR}/rust-toolchain.toml" "toolchain.channel")"
  if [[ ! "$rust_channel" =~ ^([0-9]+\.[0-9]+(\.[0-9]+)?|(stable|beta|nightly)(-[0-9]{4}-[0-9]{2}-[0-9]{2})?)$ ]]; then
    die "Unexpected rust-toolchain.toml channel value: '${rust_channel}'"
  fi
  crate_version="$(read_toml_field "${DEST_DIR}/knot2/crates/knot-server/Cargo.toml" "package.version")"
  log "Upstream rust-toolchain.toml channel: ${rust_channel}"
  log "Upstream knot-server crate version: ${crate_version}"

  if [[ "$UPSTREAM_TAG" != "knot-v${crate_version}" ]]; then
    log "WARNING: Tag '${UPSTREAM_TAG}' does not match knot-server version 'v${crate_version}'"
  fi

  applied_patches="$(apply_target_patches)"

  write_output "rust_toolchain" "$rust_channel"
  write_output "crate_version" "$crate_version"
  write_output "applied_patches" "$applied_patches"
}

main "$@"
