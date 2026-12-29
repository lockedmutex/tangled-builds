# Tangled Knot Binary Builds

> **Unofficial Community Build Project**: This repository automatically builds and distributes
> unofficial `knot-server` binaries from the official Tangled source code. It is **not affiliated
> with, maintained by, or endorsed by** Tangled or Tangled Labs Oy.

Upstream repository: <https://tangled.org/tangled.org/core> (tags: <https://tangled.org/tangled.org/core/tags>, Cargo package: `knot-server`).

## Build Targets

| Rust Target | Architecture | libc | Linking | Toolchain | Archive Name Pattern |
|---|---|---|---|---|---|
| `aarch64-unknown-linux-musl` | ARM64 | musl | Static | Rust + Zig + `cargo-zigbuild` | `knot-server-vX.Y.Z-aarch64-unknown-linux-musl.tar.gz` |
| `x86_64-unknown-linux-musl` | x86-64 | musl | Static | Rust + Zig + `cargo-zigbuild` | `knot-server-vX.Y.Z-x86_64-unknown-linux-musl.tar.gz` |
| `riscv64gc-unknown-linux-musl` | RISC-V 64-bit | musl | Static | Rust + Zig + `cargo-zigbuild` | `knot-server-vX.Y.Z-riscv64gc-unknown-linux-musl.tar.gz` |
| `aarch64-unknown-linux-gnu` | ARM64 | glibc | Dynamic | Rust (native `ubuntu-26.04-arm`) | `knot-server-vX.Y.Z-aarch64-unknown-linux-gnu-glibc<M.N>.tar.gz` |
| `x86_64-unknown-linux-gnu` | x86-64 | glibc | Dynamic | Rust (native `ubuntu-latest`) | `knot-server-vX.Y.Z-x86_64-unknown-linux-gnu-glibc<M.N>.tar.gz` |
| `aarch64-linux-android` | ARM64 (`arm64-v8a`) | Bionic | Dynamic | Android NDK + `cargo-ndk` (API 26) | `knot-server-vX.Y.Z-aarch64-linux-android.tar.gz` |

### musl vs glibc vs Bionic

- **musl (static)**: Self-contained Linux binaries with no `PT_INTERP` dynamic loader and no `DT_NEEDED` shared library dependencies. Portable across Linux distributions (including minimal containers) and usable on Android via PRoot.
- **glibc (dynamic)**: Built natively on GitHub's latest Ubuntu runners (`ubuntu-latest` / `ubuntu-26.04-arm`). The exact maximum required `GLIBC_*` symbol version discovered via `readelf -VW` is appended to each archive filename (for example, `glibc2.43` or lower if the binary only references older symbols).
- **Bionic (dynamic)**: Standalone Android executables linked only against Android's Bionic system linker (`/system/bin/linker64`) and system libraries, built for Termux without root, Docker, a PRoot distro, or a glibc layer.

## Downloading and Verifying Releases

Download the archive for your platform plus `SHA256SUMS` from GitHub Releases.

### Verify SHA-256 Checksum

```sh
sha256sum -c SHA256SUMS --ignore-missing
```

### Verify Build Provenance

Public repository releases include signed SLSA build provenance generated with `actions/attest` (v4):

```sh
gh attestation verify knot-server-v1.21.0-x86_64-unknown-linux-musl.tar.gz \
  --repo <OWNER>/<REPO>
```

Note: GitHub artifact attestations work automatically on public repositories and require GitHub Enterprise Cloud on private repositories.

Each archive contains:

- `knot-server`: Compiled release binary
- `BUILD_INFO.txt` and `metadata.json`: Source tag, commit hash, target, ELF details, toolchain versions, minimum runtime requirements, applied patches, and validation status
- `LICENSE-UPSTREAM`, `LICENSE-UPSTREAM-BRAND`, `third_party/gix-pack/LICENSE-*`: Upstream and vendored license texts
- `DEPENDENCY-LICENSES.txt`: Resolved runtime and build dependency license inventory generated via `cargo metadata --locked`
- `LICENSE-PACKAGING`: BSD-2-Clause license for this repository's build scripts and workflows

## Installation

### Linux (musl or glibc)

```sh
tar -xzf knot-server-vX.Y.Z-<target>.tar.gz
install -m 0755 knot-server-vX.Y.Z-<target>/knot-server /usr/local/bin/knot-server
knot-server config-template > config.toml
# Edit config.toml and set your master key environment variable, then:
knot-server --config config.toml validate
knot-server --config config.toml
```

### Minimum glibc Requirements

`*-linux-gnu-glibc<M.N>` archives require a host glibc version greater than or equal to `<M.N>`. Check your system with:

```sh
ldd --version
```

If your distribution ships an older glibc (for example Debian 12 or Ubuntu 22.04/24.04), download the statically linked `*-linux-musl` archive instead.

### Android (Termux Native Bionic)

Native Bionic builds target **Android API 26 (Android 8.0+)**, which covers Android 11 (API 30) and newer.

```sh
pkg install ca-certificates
export SSL_CERT_FILE="$PREFIX/etc/tls/cert.pem"

tar -xzf knot-server-vX.Y.Z-aarch64-linux-android.tar.gz
chmod +x knot-server-vX.Y.Z-aarch64-linux-android/knot-server
./knot-server-vX.Y.Z-aarch64-linux-android/knot-server --config /path/to/config.toml
```

> **Validation notice**: Android Bionic binaries cannot be executed natively on `x86_64` GitHub-hosted runners. CI verifies compilation and static ELF/Bionic linkage only; runtime status is marked `unverified` in release notes until verified on an Android device or emulator.

### Android Fallback (Termux + PRoot + Static musl)

The `aarch64-unknown-linux-musl` static binary runs on Android via PRoot to provide `/etc/resolv.conf`. This has been verified on an unrooted Redmi Note 8 running Android 11:

```sh
export SSL_CERT_FILE="$PREFIX/etc/tls/cert.pem"
unset SSL_CERT_DIR

proot \
  -b "$PREFIX/etc/resolv.conf:/etc/resolv.conf" \
  ./knot-server --config /path/to/config.toml
```

This PRoot fallback is distinct from native Android Bionic support: it runs the static Linux `musl` binary rather than an Android-targeted Bionic binary.

## Android Compatibility Patches

Linux (`musl` and `gnu`) binaries are built from **unmodified upstream source**. Android targets apply minimal, version-specific patches under `patches/`:

1. **`knot-v1.21.0-android-tls.patch`** (required for Android):
   - Upstream `knot-server` uses `reqwest` 0.13 with its default `rustls-platform-verifier` backend, which panics on Android outside an initialized JVM/JNI context:
     `rustls-platform-verifier-0.6.2/src/android.rs:94:10: Expect rustls-platform-verifier to be initialized`
   - Adds `knot_runtime::reqwest_client_builder()` to load PEM CA roots from `SSL_CERT_FILE` (or fall back to `/apex/com.android.conscrypt/cacerts` on Android 14+ and `/system/etc/security/cacerts` on Android 13 and older), plus optional `KNOT_EXTRA_CA_FILE`, passing them to `reqwest::ClientBuilder::tls_certs_only(...)`.
   - Fails closed if no root certificates can be loaded. Full `rustls` WebPKI certificate chain, expiry, and hostname verification remain enabled. No new Cargo crates or `Cargo.lock` edits are required.
   - Updates all 5 runtime `reqwest` client construction sites (`knot-runtime/src/http.rs`, `knot-server/src/main.rs`, `knot-server/src/admin.rs`, `knot-server/src/doctor.rs`, `knot-xrpc/src/analytics.rs`).
2. **`knot-v1.21.0-android-dns.patch`** (optional for Android):
   - Upstream `knot-runtime/src/dns.rs` uses `hickory_resolver::TokioAsyncResolver::tokio_from_system_conf()`, which reads `/etc/resolv.conf` (absent on Android).
   - Adds a fallback on Android to parse `$PREFIX/etc/resolv.conf` via `hickory_resolver::system_conf::parse_resolv_conf` when running inside Termux.

If a future upstream release changes context so a required patch cannot apply cleanly, the Android build jobs fail loudly rather than publishing an unpatched binary.

## Automated Release Discovery & Manual Execution

The GitHub Actions workflow [`.github/workflows/build-release.yml`](.github/workflows/build-release.yml):

- Runs every 6 hours (`17 */6 * * *`)
- Queries `git ls-remote --tags` directly from `https://tangled.org/tangled.org/core`
- Accepts only strict `knot-vX.Y.Z` tags (ignoring unrelated tags such as `cli-v*` and excluding prereleases unless enabled)
- Sorts tags using SemVer 2.0.0 precedence and resolves peeled commit SHAs for annotated tags
- Skips versions that already have a published (non-draft) GitHub Release
- Prevents overlapping runs using workflow `concurrency`
- Publishes all targets that compiled cleanly (`fail-fast: false`), listing any failed targets prominently in the release notes

### Manual Trigger (`workflow_dispatch`)

From **Actions -> Build and Release Tangled Knot -> Run workflow**, you can set:

- `tag`: Specific upstream Knot tag (for example `knot-v1.21.0`). Strictly validated before use.
- `include_prereleases`: Include prerelease tags during automatic discovery.
- `force_rebuild`: Build even if a release already exists (the publish job still refuses to overwrite any published release).

## Repository Structure

```text
.github/workflows/build-release.yml   # CI/CD workflow (pinned full commit SHAs)
patches/                              # Minimal Android compatibility patches
scripts/
  discover-release.sh                 # Upstream tag discovery, SemVer sort, commit resolution
  prepare-upstream.sh                 # Exact commit checkout, toolchain parsing, patch application
  build-target.sh                     # Per-target build dispatcher and toolchain recording
  verify-and-test.sh                  # ELF checks, glibc/Bionic verification, Linux smoke tests
  package-release.sh                  # Tarball creation, BUILD_INFO.txt, dependency license inventory
  render-release-notes.sh             # Release notes Markdown generator
  publish-release.sh                  # SHA256SUMS, duplicate-release guard, gh release create
LICENSE                               # BSD-2-Clause (this repository's original files only)
README.md
.gitignore
```

## Build Reproducibility Notes

- Builds respect upstream's `rust-toolchain.toml` channel and pass `--locked` to Cargo (never modifying `Cargo.lock`).
- Zig (`0.17.1`), `cargo-zigbuild` (`0.25.1`), `cargo-ndk` (`4.1.2`), and Android NDK (`r27d` / `27.3.13750724`) are pinned to exact versions; GitHub Actions are pinned to major version tags (e.g. `@v7`).
- Exact compiler, tool, and host versions are captured in `BUILD_INFO.txt` and `metadata.json`.
- Bit-for-bit reproducible builds are **not** claimed or verified.

## Licensing

- **This repository** (`.github/`, `scripts/`, `README.md`, and packaging files): licensed under **BSD-2-Clause** (see [`LICENSE`](LICENSE)).
- **Distributed upstream binaries**: `knot-server` is licensed by upstream under the **MIT License** (with brand-asset exceptions under `LicenseRef-Tangled-Brand`), and bundled third-party dependencies remain subject to their respective licenses. Applicable license notices are included in every release archive.

## Known Limitations & Reporting Issues

- Linux `glibc` builds target the modern glibc provided by GitHub's latest Ubuntu runners (`ubuntu-latest` / `ubuntu-26.04-arm`).
- 32-bit ARM (`armv7-linux-androideabi`) is not built because upstream `knot-xrpc` overflows 32-bit `usize` (`8 * 1024 * 1024 * 1024`), and this repository avoids patching upstream pack-limit logic for 32-bit targets.
- `riscv64gc-unknown-linux-musl` is cross-compiled via `cargo-zigbuild` and smoke-tested under `qemu-user` emulation on `x86_64` runners (not verified on native hardware).
- `powerpc64le-unknown-linux-musl` is currently omitted because upstream `Cargo.lock` pins `rustix v1.1.4`, which fails to compile for `powerpc64le-unknown-linux-musl` (`E0659` ambiguous `STATX_*` constants; fixed in `rustix >= 1.1.5`).
- Android runtime verification (TLS handshake, DNS TXT lookup, HTTP/SSH serving, and jemalloc background threads on Android 11+) is not run on GitHub-hosted `x86_64` runners.
- `tokio-tungstenite` uses `rustls-native-certs`, so WebSocket TLS connections on Android still rely on `SSL_CERT_FILE` / `SSL_CERT_DIR`.
- For build, packaging, or Android compatibility issues with these unofficial binaries, open an issue in this repository and attach `BUILD_INFO.txt` and `metadata.json` from the archive. Report upstream `knot-server` bugs to <https://tangled.org/tangled.org/core>.
