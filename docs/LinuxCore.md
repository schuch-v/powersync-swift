# Package the PowerSync SQLite core for Linux

This tool prepares a [SwiftPM static library artifact][se-0482] for
GNU/Linux x86-64 and AArch64. The root SDK does not yet consume the ZIP.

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
The ZIP is written to the SDK checkout's `.build` directory. Use `--output`
to write it elsewhere.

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

[se-0482]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md
[release]: https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.5
