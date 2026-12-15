# Linux core link proof

This standalone SwiftPM package consumes the official PowerSync Rust static
archives as a [SE-0482 artifact bundle][se-0482]. The root SDK manifest and its
Apple XCFramework dependency are unchanged.

## Run on Linux x86-64

With Swift 6.4, Python 3, `unzip`, a C toolchain, and SQLite development
headers/libraries (SQLite 3.44 or later):

```sh
cd Demos/LinuxCoreLink
python3 package-core.py
swift package compute-checksum .build/PowerSyncLinuxCore.artifactbundle.zip
swift run --explicit-target-dependency-import-check error LinuxCoreLink
```

The executable checks that `powersync_rs_version()` is initially unavailable.
It registers the archive's `sqlite3_powersync_init` via `sqlite3_auto_extension`,
then opens a new in-memory SQLite connection and checks that the SQL function
returns exactly one text row, `0.5.5/06ed37df`. Registering through SQLite supplies
the `sqlite3_api_routines` table that the upstream loadable-extension ABI needs.
The archive is linked at build time; there is no PowerSync `.so` to load.

For a Debian host without the Swift runtime dependencies installed, run the proof
in rootless Podman with an existing mise Debian x86-64 toolchain. From this
directory, after generating the bundle:

```sh
toolchain="$(mise where swift@6.4.3)"
podman run --rm --pull=never \
  -v "$PWD:/harness" -v "$toolchain:/toolchain:ro" \
  -w /harness docker.io/library/debian:13 bash -euc '
    apt-get -qq update
    DEBIAN_FRONTEND=noninteractive apt-get -qq install --no-install-recommends \
      build-essential ca-certificates libcurl4t64 libncurses6 libpython3.13 \
      libsqlite3-dev libxml2 libzstd1 libuuid1 pkgconf unzip
    export PATH=/toolchain/usr/bin:$PATH
    swift --version
    swift run --scratch-path .build/podman --explicit-target-dependency-import-check error LinuxCoreLink
    swift run -c release --scratch-path .build/podman --explicit-target-dependency-import-check error LinuxCoreLink
    bin=$(swift build --scratch-path .build/podman --show-bin-path)/LinuxCoreLink
    nm --defined-only "$bin" | grep " T sqlite3_powersync_init$"
    readelf -d "$bin" | grep NEEDED
  '
```

Expected output on Debian 13 with Swift 6.4.3:

```text
SQLite 3.46.1: powersync_rs_version() = 0.5.5/06ed37df
```

## Provenance and archive inspection

- SDK tag `1.17.3` is `c0479a67b8234924ef7e10ff63745710c1b443c7`.
  Its `Package.swift` and `Package.resolved` pin `powersync-sqlite-core-swift`
  `0.5.5` at `c5da24dc1ae927c816498366b6d52cf9d56ddf59`. That wrapper
  references the XCFramework on the core `v0.5.5` release.
- The [core `v0.5.5` release][release] is stable and immutable. Its tag resolves
  to `06ed37dfc14d0c013533f5acfaf2cd05e4cb4316`. The tagged
  [`tool/build_linux.sh`][linux-build] builds `powersync_loadable` for both
  GNU/Linux triples. The official `static_libs.zip` (SHA-256
  `f28c7dc641ac13a6085918a885e545b84dd1ecd013fa8d45ae41026070fe0c0f`)
  supplies `libpowersync_x64.linux.a` and `libpowersync_aarch64.linux.a`.
- `package-core.py` pins the SHA-256 of every download and both extracted
  archives. It writes the variant metadata and produces a deterministic local
  ZIP with SHA-256 `1c7449b54c1fa1a31b2a106181b7516638e73291d22f97ea2a6605586d964826`.
  Both `.a` files verified against GitHub's upstream build provenance for the
  exact release tag and source commit.

To inspect the generated artifact (optionally verify the upstream attestations
with an authenticated `gh`):

```sh
inspect="$(mktemp -d)"
python3 -m zipfile -e .build/PowerSyncLinuxCore.artifactbundle.zip "$inspect"
for archive in "$inspect"/PowerSyncLinuxCore.artifactbundle/*/*.linux.a; do
  sha256sum "$archive"
  ar t "$archive" | wc -l
  readelf -h "$archive" | awk '/Class:|Data:|Type:|Machine:/ {print}' | sort -u
  nm --extern-only --defined-only "$archive" | grep ' T sqlite3_powersync_init$'
  comm -23 \
    <(nm -gP --undefined-only "$archive" | awk '$2 == "U" {print $1}' | sort -u) \
    <(nm -gP --defined-only "$archive" | awk '$2 ~ /^[A-Z]$/ {print $1}' | sort -u)
  gh attestation verify "$archive" --repo powersync-ja/powersync-sqlite-core \
    --predicate-type https://slsa.dev/provenance/v1 --source-ref refs/tags/v0.5.5 \
    --source-digest 06ed37dfc14d0c013533f5acfaf2cd05e4cb4316
done
```

Each archive contains 17 little-endian ELF64 relocatable objects, for x86-64
and AArch64 respectively, and defines `sqlite3_powersync_init`. The external
strong references after subtracting archive definitions are identical:
`bcmp`, `close`, `dlsym`, `__errno_location`, `memcmp`, `memcpy`, `memmove`,
`memset`, `open`, `poll`, `read`, `strlen`, `syscall`. There are no direct
SQLite or pthread symbol dependencies in either archive. The harness explicitly
links `dl` for `dlsym` (provided by libc on the tested glibc) and uses the
system SQLite for its own SQLite calls.

The x86-64 executable defines `sqlite3_powersync_init` and has a `NEEDED`
entry for `libsqlite3.so.0` and none for a PowerSync shared library. The x86-64
archive also passed a whole-archive shared link with `cc -shared -Wl,-z,defs`
and `-ldl` on Debian 13. The AArch64 archive was packaged and inspected, and
its members successfully combined with `ld.lld -r --whole-archive`; there was
no arm64 Swift build or runtime test. Apple and Linux CI were not run.

## Redistribution

The core's [Apache-2.0 license][license] §4 requires accompanying the distributed
work with the license, retaining applicable notices, and marking modified files
where applicable. The generated ZIP includes the upstream `LICENSE`, `NOTICE`
(Journey Mobile copyright), and release CycloneDX `bom.json`. The `.a` files
are copied byte for byte.

The upstream SBOM inventories dependencies. Before distributing an artifact,
collect the applicable copyright and license texts for linked crates using the
tagged `Cargo.lock` (including MIT and Zlib dependencies and the selected terms
for dual-licensed crates). Also cover Rust runtime code from the nightly
`build-std` build: the upstream toolchain pin `nightly-2026-04-10` resolves to
Rust commit `f5eca4fcfa908d1e038afd19c6e746f075859130`. At that revision, `core`,
`alloc`, and `panic_abort` declare `MIT OR Apache-2.0`; [compiler-builtins][],
whose objects appear in both archives, declares
`MIT AND Apache-2.0 WITH LLVM-exception AND (MIT OR Apache-2.0)`.
The local ZIP has not had that redistribution review.

[se-0482]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md
[release]: https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.5
[linux-build]: https://github.com/powersync-ja/powersync-sqlite-core/blob/v0.5.5/tool/build_linux.sh
[license]: https://github.com/powersync-ja/powersync-sqlite-core/blob/v0.5.5/LICENSE
[compiler-builtins]: https://github.com/rust-lang/rust/blob/f5eca4fcfa908d1e038afd19c6e746f075859130/library/compiler-builtins/compiler-builtins/Cargo.toml
