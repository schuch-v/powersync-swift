# Linux core link proof

This standalone SwiftPM package consumes the official PowerSync Rust static
archives as a [SE-0482 artifact bundle][se-0482]. The root SDK manifest and its
Apple XCFramework dependency are unchanged.

## Run on Linux x86-64

With Swift 6.4, Python 3.9 or later, `unzip`, a C toolchain, and SQLite development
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
  archives. Two generations of the notice-bearing ZIP produced identical bytes
  and SwiftPM reported SHA-256
  `2bbce54e12ef5de6621ee864152e555e56c5501bb54a5ebcc05f305eec898845`.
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

## Redistribution notices

The ZIP preserves the core's [Apache-2.0 license][license], upstream `NOTICE`
and release `bom.json` alongside the original `.a` bytes. It also contains
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and the original crate and Rust
runtime license texts under `licenses/`, plus marked source attribution
headers. [notice-sources.json](notice-sources.json) pins those inputs and is
included in the ZIP at `licenses/sources.json`. The notices explain the license
choices and which entries are included conservatively.

The archive inputs were matched to the release attestation and Linux job log.
To reproduce the crate graph from the tagged core source with the pinned Rust
toolchain, run this for each triple:

```sh
for triple in x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu; do
  cargo tree --locked -p powersync_loadable --target "$triple" \
    --features nightly --edges normal,no-proc-macro --format '{p};{l}'
done
```

## Core-only SDK consumer wiring

For a separate consumer, have the SDK fork expose a core-only library product,
for example `PowerSyncSQLiteCore`, backed on Linux by a thin Swift or C target
that depends on the SE-0482 `PowerSyncLinuxCore` binary target, declares `dl`,
and exposes the SQLite registration function. The target needs the same SQLite
interface as its caller. The product graph need not include `PowerSync`,
`PowerSyncGRDB`, or the rest of the SDK Swift sources. Keep the
existing core XCFramework route for Apple; the SDK manifest must only select
the Linux binary on Linux. A separate core-only package in the fork can also
give the Linux smoke target a Swift 6.4 manifest without changing the existing
SDK manifest's tools version.

For local validation, a consumer smoke target can take the fork or its
core-only package by `.package(path:)` and depend on the core-only library
product explicitly. Its job is to register the extension, open SQLite, and
query `powersync_rs_version()`. A separate scratch SwiftPM consumer using
`.package(path:)` and `.product(name: "PowerSyncSQLiteCore", ...)` returned
`0.5.5/06ed37df` on Linux x86-64 with the exact notice-bearing ZIP.
Switch to a commit-pinned fork and a checksum-pinned release asset only once
those exist. SDK platform work and shared-SQLite integration are separate steps.

[se-0482]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md
[release]: https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.5
[linux-build]: https://github.com/powersync-ja/powersync-sqlite-core/blob/v0.5.5/tool/build_linux.sh
[license]: https://github.com/powersync-ja/powersync-sqlite-core/blob/v0.5.5/LICENSE
