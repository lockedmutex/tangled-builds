#!/usr/bin/env bash
set -euo pipefail

# Renders Markdown release notes from collected per-target metadata JSON files.

DIST_DIR="${DIST_DIR:-dist}"
RELEASE_TAG="${RELEASE_TAG:?RELEASE_TAG is required}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:?UPSTREAM_COMMIT is required}"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-OWNER/REPO}"
OUT_FILE="${OUT_FILE:-${DIST_DIR}/RELEASE_NOTES.md}"

render_notes() {
  python3 - "$DIST_DIR" "$RELEASE_TAG" "$UPSTREAM_COMMIT" "$GITHUB_REPOSITORY" "$OUT_FILE" <<'PY'
import glob
import json
import os
import sys

dist_dir, release_tag, upstream_commit, gh_repo, out_file = sys.argv[1:6]

expected_targets = [
    ("aarch64-unknown-linux-musl", "ARM64", "musl", "static"),
    ("x86_64-unknown-linux-musl", "x86-64", "musl", "static"),
    ("riscv64gc-unknown-linux-musl", "RISC-V 64-bit", "musl", "static"),
    ("powerpc64le-unknown-linux-musl", "PowerPC 64-bit LE", "musl", "static"),
    ("aarch64-unknown-linux-gnu", "ARM64", "glibc", "dynamic"),
    ("x86_64-unknown-linux-gnu", "x86-64", "glibc", "dynamic"),
    ("aarch64-linux-android", "ARM64 (arm64-v8a)", "Bionic", "dynamic"),
]

found = {}
for path in sorted(glob.glob(os.path.join(dist_dir, "metadata-*.json"))):
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    found[data["target"]] = data

missing = [t[0] for t in expected_targets if t[0] not in found]
built_count = len(found)
total_count = len(expected_targets)

lines = [
    "> **Unofficial Community Build**: These binaries are automatically built from upstream",
    "> Tangled source by an independent repository and are **not affiliated with or endorsed by**",
    "> Tangled or Tangled Labs Oy.",
    "",
    "## Upstream Reference",
    "",
    "- **Repository**: https://tangled.org/tangled.org/core",
    f"- **Tag**: `{release_tag}`",
    f"- **Commit**: `{upstream_commit}`",
    "- **Cargo package**: `knot-server`",
    "",
    "## Targets & Validation Status",
    "",
]

if missing:
    lines.extend([
        f"> **Partial release ({built_count}/{total_count} targets built)**: The following target(s) failed or were not produced in this run: "
        + ", ".join(f"`{t}`" for t in missing) + ".",
        "",
    ])

lines.extend([
    "| Target | Arch | libc / Linking | Archive | Min Runtime | Static Check | Runtime Test | TLS/DNS Probe | Patches |",
    "|---|---|---|---|---|---|---|---|---|",
])

for target, arch, libc, linking in expected_targets:
    m = found.get(target)
    if not m:
        lines.append(
            f"| `{target}` | {arch} | {libc} ({linking}) | **NOT BUILT** | — | failed/missing | — | — | — |"
        )
        continue
    val = m["validation"]
    patches = ", ".join(f"`{p}`" for p in m["patches_applied"]) if m["patches_applied"] else "none"
    lines.append(
        f"| `{target}` | {arch} | {m['libc']} ({m['linking']}) | `{m['archive_name']}` "
        f"| {m['min_runtime_requirements']} | {val['static_validation']} "
        f"| {val['runtime_smoke_test']} | {val['tls_dns_probe']} | {patches} |"
    )

lines.extend([
    "",
    "Validation meanings:",
    "- **smoke-tested**: ELF checks passed, server booted cleanly on loopback, and `/xrpc/_health` responded HTTP 200.",
    "- **unverified**: Compilation and static ELF/linker checks passed, but the binary could not be executed on the CI runner.",
    "",
    "## Verify Downloads",
    "",
    "### SHA-256 checksums",
    "",
    "```sh",
    "sha256sum -c SHA256SUMS --ignore-missing",
    "```",
    "",
    "### GitHub artifact provenance",
    "",
    "```sh",
    f"gh attestation verify <archive>.tar.gz --repo {gh_repo}",
    "```",
    "",
    "## Installation Notes",
    "",
    "### Linux (musl static or glibc dynamic)",
    "",
    "```sh",
    "tar -xzf <archive>.tar.gz",
    "install -m 0755 <archive-dir>/knot-server /usr/local/bin/knot-server",
    "knot-server --config /path/to/config.toml",
    "```",
    "",
    "For `*-linux-gnu-glibcX.Y` builds, check your host version with `ldd --version`.",
    "Use the statically linked `*-linux-musl` build if your system has an older glibc.",
    "",
    "### Android (Termux native Bionic)",
    "",
    "```sh",
    "export SSL_CERT_FILE=\"$PREFIX/etc/tls/cert.pem\"",
    "tar -xzf knot-server-" + release_tag.removeprefix("knot-") + "-aarch64-linux-android.tar.gz",
    "./knot-server-" + release_tag.removeprefix("knot-") + "-aarch64-linux-android/knot-server --config /path/to/config.toml",
    "```",
    "",
    "Android native Bionic builds are patched to load PEM CA roots from `SSL_CERT_FILE`",
    "(or Android system CA directories) via `reqwest::ClientBuilder::tls_certs_only`",
    "with full TLS certificate and hostname verification preserved, and to fall back to",
    "`$PREFIX/etc/resolv.conf` for DNS TXT lookups. Check the table above for whether",
    "Android runtime compatibility has been device-verified for this release.",
    "",
    "### Android (Termux PRoot + static musl fallback)",
    "",
    "Verified on an unrooted Redmi Note 8 running Android 11:",
    "",
    "```sh",
    "export SSL_CERT_FILE=\"$PREFIX/etc/tls/cert.pem\"",
    "unset SSL_CERT_DIR",
    "proot -b \"$PREFIX/etc/resolv.conf:/etc/resolv.conf\" \\",
    "    ./knot-server --config /path/to/config.toml",
    "```",
    "",
    "## Licensing",
    "",
    "- Repository workflows, scripts, and documentation: **BSD-2-Clause** (`LICENSE-PACKAGING`).",
    "- Distributed `knot-server` binaries and dependencies: **MIT** and applicable third-party",
    "  licenses (`LICENSE-UPSTREAM`, `LICENSE-UPSTREAM-BRAND`, `third_party/`, and `DEPENDENCY-LICENSES.txt`).",
    "",
    "## Known Limitations",
    "",
    "- Linux glibc binaries are compiled on GitHub's latest Ubuntu runner; the exact maximum required `GLIBC_*` symbol version is encoded in each archive filename.",
    "- Android Bionic binaries cannot be executed natively on `x86_64` GitHub-hosted runners, so CI validates compilation and static ELF/Bionic linkage only.",
    "- `tokio-tungstenite` relies on `SSL_CERT_FILE` / `SSL_CERT_DIR` for WebSocket TLS roots on Android.",
    "- Exact toolchain versions and host details for each binary are included in `BUILD_INFO.txt` and `metadata.json` inside each archive.",
    "",
])

with open(out_file, "w", encoding="utf-8") as out:
    out.write("\n".join(lines))
PY
}

main() {
  mkdir -p "$DIST_DIR"
  render_notes
  printf 'Rendered release notes to %s\n' "$OUT_FILE" >&2
}

main "$@"
