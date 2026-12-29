#!/usr/bin/env bash
set -euo pipefail

# Packages a validated knot-server binary together with build metadata,
# upstream and third-party license notices, and SHA-256 checksums.

UPSTREAM_DIR="${UPSTREAM_DIR:-upstream}"
BINARY="${BINARY:?BINARY is required}"
META_IN="${META_IN:?META_IN is required}"
TARGET="${TARGET:?TARGET is required}"
DIST_DIR="${DIST_DIR:-dist}"
REPO_LICENSE="${REPO_LICENSE:-LICENSE}"

log() {
  printf '%s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

generate_dependency_licenses() {
  local out_file="$1"
  local meta_json
  meta_json="$(mktemp)"

  log "Collecting resolved dependency license inventory for ${TARGET}"
  (
    cd "$UPSTREAM_DIR"
    cargo metadata --locked --format-version 1 --filter-platform "$TARGET"
  ) >"$meta_json"

  python3 - "$meta_json" "$out_file" <<'PY'
import json
import os
import sys

meta_path, out_path = sys.argv[1], sys.argv[2]
with open(meta_path, "r", encoding="utf-8") as handle:
    meta = json.load(handle)

packages = {pkg["id"]: pkg for pkg in meta["packages"]}
nodes = {node["id"]: node for node in meta["resolve"]["nodes"]}

roots = [pkg["id"] for pkg in meta["packages"] if pkg["name"] == "knot-server"]
if not roots:
    raise SystemExit("knot-server package not found in cargo metadata output")

# Walk runtime and build-script dependencies only (exclude dev-dependencies).
visited = set()
stack = list(roots)
while stack:
    pkg_id = stack.pop()
    if pkg_id in visited:
        continue
    visited.add(pkg_id)
    node = nodes.get(pkg_id)
    if not node:
        continue
    for dep in node.get("deps", []):
        kinds = dep.get("dep_kinds", [])
        if not kinds or any(dk.get("kind") in (None, "build") for dk in kinds):
            stack.append(dep["pkg"])

selected = sorted(
    (packages[pid] for pid in visited if pid in packages),
    key=lambda p: (p["name"], p["version"]),
)

lines = [
    "Third-party dependency license inventory for knot-server",
    f"Resolved package count (runtime + build): {len(selected)}",
    "Note: Packaging scripts/workflows in tangled-builds are licensed separately under BSD-2-Clause.",
    "Upstream knot-server and dependencies remain under their respective licenses below.",
    "",
]

extra_license_files = []
for pkg in selected:
    name = pkg["name"]
    version = pkg["version"]
    lic = pkg.get("license") or ""
    lic_file = pkg.get("license_file") or ""
    repo = pkg.get("repository") or ""
    source = pkg.get("source") or "workspace-path"

    if not lic and lic_file:
        lic_display = f"file:{lic_file}"
    elif lic:
        lic_display = lic
    else:
        lic_display = "UNSPECIFIED (check upstream crate source)"

    lines.append(f"- {name} {version} | {lic_display} | {repo or source}")

    if lic_file:
        manifest_dir = os.path.dirname(pkg["manifest_path"])
        full_lic = os.path.join(manifest_dir, lic_file)
        if os.path.isfile(full_lic) and os.path.getsize(full_lic) <= 200_000:
            extra_license_files.append((name, version, lic_file, full_lic))

if extra_license_files:
    lines.append("")
    lines.append("=" * 72)
    lines.append("Bundled crate license_file texts")
    lines.append("=" * 72)
    for name, version, rel_path, full_path in extra_license_files:
        lines.append("")
        lines.append(f"--- {name} {version} ({rel_path}) ---")
        with open(full_path, "r", encoding="utf-8", errors="replace") as lf:
            lines.append(lf.read().rstrip())

with open(out_path, "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY

  rm -f "$meta_json"
}

write_build_info() {
  local meta_file="$1"
  local binary_sha256="$2"
  local out_file="$3"

  python3 - "$meta_file" "$binary_sha256" "$out_file" <<'PY'
import json
import sys

meta_path, bin_sha, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(meta_path, "r", encoding="utf-8") as handle:
    m = json.load(handle)

tc = m["toolchain"]
val = m["validation"]
elf = m["elf"]
patches = ", ".join(m["patches_applied"]) if m["patches_applied"] else "none"
needed = ", ".join(elf["needed_libs"]) if elf["needed_libs"] else "none"

lines = [
    "Unofficial Tangled Knot Server Binary Build",
    "==========================================",
    "This archive is produced by an unofficial community build project and is not",
    "affiliated with or endorsed by Tangled or Tangled Labs Oy.",
    "",
    f"Upstream Repository : https://tangled.org/tangled.org/core",
    f"Upstream Tag        : {m['upstream_tag']}",
    f"Upstream Commit     : {m['upstream_commit']}",
    f"Binary SHA-256      : {bin_sha}",
    "",
    f"Target Triple       : {m['target']}",
    f"Architecture / ELF  : {elf['class']} / {elf['machine']} ({elf['type']})",
    f"libc / Linking      : {m['libc']} / {m['linking']}",
    f"Dynamic Interpreter : {elf['interpreter'] or 'none (statically linked)'}",
    f"DT_NEEDED Libraries : {needed}",
    f"Min Runtime Req.    : {m['min_runtime_requirements']}",
    f"Patches Applied     : {patches}",
    "",
    "Validation Status",
    "-----------------",
    f"Compiled            : {val['compiled']}",
    f"Static Validation   : {val['static_validation']}",
    f"Runtime Smoke Test  : {val['runtime_smoke_test']}",
    f"TLS/DNS Probe       : {val['tls_dns_probe']}",
    "",
    "Toolchain Versions",
    "------------------",
    f"rustc               : {tc['rustc']}",
    f"cargo               : {tc['cargo']}",
    f"zig                 : {tc.get('zig') or 'n/a'}",
    f"cargo-zigbuild      : {tc.get('cargo_zigbuild') or 'n/a'}",
    f"cargo-ndk           : {tc.get('cargo_ndk') or 'n/a'}",
    f"Android NDK Rev.    : {tc.get('android_ndk_revision') or 'n/a'}",
    f"Android API / ABI   : {tc.get('android_api') or 'n/a'} / {tc.get('android_abi') or 'n/a'}",
    f"cmake               : {tc.get('cmake') or 'n/a'}",
    f"Host CC             : {tc.get('host_cc') or 'n/a'}",
    f"Host OS             : {tc.get('host_os') or 'n/a'}",
    f"Host glibc          : {tc.get('host_glibc') or 'n/a'}",
    "",
    "Licensing",
    "---------",
    "Build workflows, scripts, and documentation from this repository are licensed",
    "under BSD-2-Clause (see LICENSE-PACKAGING). The knot-server binary and its",
    "dependencies remain subject to upstream MIT and applicable third-party",
    "licenses (see LICENSE-UPSTREAM, LICENSE-UPSTREAM-BRAND, third_party/, and",
    "DEPENDENCY-LICENSES.txt).",
]

with open(out_path, "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY
}

copy_licenses() {
  local stage_dir="$1"

  if [[ -f "${UPSTREAM_DIR}/license" ]]; then
    cp "${UPSTREAM_DIR}/license" "${stage_dir}/LICENSE-UPSTREAM"
  else
    die "Upstream license file not found at ${UPSTREAM_DIR}/license"
  fi

  if [[ -f "${UPSTREAM_DIR}/license-brand" ]]; then
    cp "${UPSTREAM_DIR}/license-brand" "${stage_dir}/LICENSE-UPSTREAM-BRAND"
  fi

  if [[ -f "$REPO_LICENSE" ]]; then
    cp "$REPO_LICENSE" "${stage_dir}/LICENSE-PACKAGING"
  else
    die "Repository BSD-2-Clause LICENSE file not found at ${REPO_LICENSE}"
  fi

  if [[ -d "${UPSTREAM_DIR}/knot2/third_party/gix-pack" ]]; then
    mkdir -p "${stage_dir}/third_party/gix-pack"
    for f in LICENSE-MIT LICENSE-APACHE; do
      if [[ -f "${UPSTREAM_DIR}/knot2/third_party/gix-pack/${f}" ]]; then
        cp "${UPSTREAM_DIR}/knot2/third_party/gix-pack/${f}" "${stage_dir}/third_party/gix-pack/${f}"
      fi
    done
  fi
}

main() {
  local archive_stem archive_name stage_root stage_dir archive_path
  local binary_sha256 archive_sha256 tmp_meta

  archive_stem="$(jq -r '.archive_stem' "$META_IN")"
  archive_name="$(jq -r '.archive_name' "$META_IN")"
  if [[ -z "$archive_stem" || "$archive_stem" == "null" ]]; then
    die "archive_stem missing in ${META_IN}"
  fi

  mkdir -p "$DIST_DIR"
  stage_root="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf \"${stage_root}\"" EXIT

  stage_dir="${stage_root}/${archive_stem}"
  mkdir -p "$stage_dir"

  cp "$BINARY" "${stage_dir}/knot-server"
  chmod 0755 "${stage_dir}/knot-server"

  copy_licenses "$stage_dir"
  generate_dependency_licenses "${stage_dir}/DEPENDENCY-LICENSES.txt"

  binary_sha256="$(sha256sum "${stage_dir}/knot-server" | awk '{print $1}')"
  tmp_meta="$(mktemp)"
  jq --arg bin_sha "$binary_sha256" '. + { binary_sha256: $bin_sha }' "$META_IN" >"$tmp_meta"
  cp "$tmp_meta" "${stage_dir}/metadata.json"
  write_build_info "$tmp_meta" "$binary_sha256" "${stage_dir}/BUILD_INFO.txt"

  archive_path="${DIST_DIR}/${archive_name}"
  log "Creating archive ${archive_path}"
  tar --sort=name -C "$stage_root" -czf "$archive_path" "$archive_stem"

  archive_sha256="$(sha256sum "$archive_path" | awk '{print $1}')"
  jq --arg arc_sha "$archive_sha256" '. + { archive_sha256: $arc_sha }' "$tmp_meta" >"${DIST_DIR}/metadata-${TARGET}.json"
  rm -f "$tmp_meta"

  printf '%s  %s\n' "$archive_sha256" "$archive_name" >"${DIST_DIR}/${archive_name}.sha256"
  log "Packaged ${archive_name} (sha256: ${archive_sha256})"
}

main "$@"
