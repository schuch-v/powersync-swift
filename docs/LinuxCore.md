# PowerSync SQLite core on Linux

On a Linux host the root Swift package exposes `PowerSyncSQLiteCore`, a
core-only library for GNU/Linux x86-64 and AArch64. It requires SwiftPM 6.4
for [static library binary targets][se-0482], `unzip`, a C toolchain, and
system SQLite 3.44 or later with development headers. The Swift SDK and its
XCFramework dependency are selected as before on Apple hosts.

On Linux x86-64, a separate SwiftPM consumer linked and ran in debug and
release with Swift 6.4.3 and SQLite 3.46.1. On AArch64 (arm64), validation
was limited to packaging and a relocatable partial link of the archive; no
Swift final link or runtime was tested. No Apple build or runtime was tested.

## Generate the local artifact

From the SDK checkout, with Python 3.9 or later:

```sh
python3 tools/linux-core/package-core.py
swift package compute-checksum .build/PowerSyncLinuxCore.artifactbundle.zip
```

The script pins the release inputs and licenses by SHA-256 and copies the
unmodified static archives from [PowerSync SQLite core v0.5.5][release]
into a deterministic ZIP. The expected ZIP checksum is
`2bbce54e12ef5de6621ee864152e555e56c5501bb54a5ebcc05f305eec898845`.
The manifest reads the ZIP from the SDK checkout's `.build` directory;
regenerate it if that directory is removed. Use `--output` to generate a
copy elsewhere for inspection or release staging.

The ZIP includes the upstream Apache-2.0 `LICENSE`, `NOTICE`, and release
SBOM, as well as the redistribution texts and source attributions listed in
[THIRD-PARTY-NOTICES.md](../tools/linux-core/THIRD-PARTY-NOTICES.md).
The pinned [notice source inventory](../tools/linux-core/notice-sources.json)
is also included. The two `.a` files can be verified individually against
the upstream build provenance after extracting the ZIP:

```sh
gh attestation verify path/to/archive.a \
  --repo powersync-ja/powersync-sqlite-core \
  --predicate-type https://slsa.dev/provenance/v1 \
  --source-ref refs/tags/v0.5.5 \
  --source-digest 06ed37dfc14d0c013533f5acfaf2cd05e4cb4316
```

## Use it from another package

For a checkout named `powersync-swift`, add
`.package(path: "/path/to/powersync-swift")` to your package dependencies
and `.product(name: "PowerSyncSQLiteCore", package: "powersync-swift")` to
your target dependencies.

```swift
import PowerSyncSQLiteCore

let result = registerPowerSyncCore()
precondition(result == 0)  // SQLITE_OK
```

Call the function before opening connections. It uses `sqlite3_auto_extension`
so SQLite can pass its API table to the statically linked PowerSync entry
point when opening each new connection. Use the same system `libsqlite3` from
your code; a separately bundled copy has its own auto-extension registry.
On a new connection, `SELECT powersync_rs_version()` should return
`0.5.5/06ed37df`. There is no PowerSync shared library to load.

## Stage a release

The Linux manifest currently uses a local ZIP. For publication, use the
immutable release asset URL and the checksum of that exact ZIP in the Linux
`binaryTarget` declaration, then test a clean consumer resolving the SDK
revision and artifact via their published URLs.

[se-0482]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md
[release]: https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.5
