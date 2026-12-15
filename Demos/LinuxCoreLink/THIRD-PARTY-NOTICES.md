# PowerSync Linux core 0.5.5 — third-party notices

These notices accompany the unmodified x86-64 and AArch64 GNU/Linux archives
from [PowerSync SQLite core v0.5.5][release]. The upstream Apache-2.0 `LICENSE`,
Journey Mobile `NOTICE`, and release `bom.json` accompany this file.

## Application crates

`licenses/crates/` contains the original license files from the versioned
crates.io packages. `licenses/sources.json` records the versions, selected
files and package SHA-256 values from the tagged [Cargo.lock][lockfile].
Where crate metadata offers a choice between MIT and Apache-2.0, these notices
use MIT. For `memchr` (`Unlicense OR MIT`), they use MIT and also preserve the
upstream `COPYING` statement. `bytes` and `zmij` are MIT. `const_format`,
`konst`, and `konst_macro_rules` are Zlib. Source-notice files retain marked
leading comments with their original file paths; they include notices from
source that may be disabled or optimized away on these targets.

The [attested Linux build job][build] ran `powersync_loadable` for both
triples with `--features nightly` and the default feature `getrandom`
(`powersync_core/getrandom` → `uuid/v4` → `getrandom`). The `static` Cargo
feature was not enabled: these are static archives of the loadable-extension
ABI. The locked normal dependency graph with proc macros excluded is the same
for both triples and agrees with the release SBOM's registry crate versions.
The three workspace crates (`powersync_loadable`, `powersync_core`, and
`powersync_sqlite_nostd`) are covered by the core's accompanying license and
notice. The manifest lists direct code generators separately: it retains their
license texts conservatively for generated source, without treating those
host-side executables or their transitive build dependencies as bundled.

The workspace generates bindings from [SQLite's public-domain headers][sqlite].
The system SQLite library and GNU/Linux system libraries are external to these
archives. The upstream SQLite headers give this blessing:

```text
May you do good and not evil.
May you find forgiveness for yourself and forgive others.
May you share freely, never taking more than you give.
```

## Rust runtime

The release job used `-Z build-std=panic_abort,core,alloc` with Rust nightly
`2026-04-10`, commit `f5eca4fcfa908d1e038afd19c6e746f075859130`. Both archive
architectures' ELF `.comment` sections identify that same compiler. The logged
build also compiled `rustc-std-workspace-core` and `compiler_builtins` `0.1.160`.
The original Rust `COPYRIGHT`, `LICENSE-MIT`, and `LICENSE-APACHE` in
`licenses/rust/` come from the pinned `rust-src` distribution. The MIT option
applies to the generally dual-licensed Rust code; files with separate terms
keep their applicable notices. The Unicode 3.0 text for `core`'s Unicode data
and notices for in-tree SIMD/architecture modules are included conservatively.

Both archives contain `compiler_builtins` members. The upstream combined
`library/compiler-builtins/LICENSE.txt` retains MIT, Apache-2.0 with the LLVM
exception, and the compiler-rt derivation notices. `LLVM-exception.txt` and
the upstream-referenced compiler-rt `CREDITS.TXT` (pinned to Rust's LLVM
submodule revision) accompany it. The credits are the upstream list, not a
claim that every listed contributor authored code in these archives.

Both archives define `libm_math` symbols within `compiler_builtins`. At the
pinned Rust commit its `math/mod.rs` imports `libm/src/math/mod.rs` directly;
this is embedded Rust libm, not the host `libm.so`. The accompanying
`library/compiler-builtins/libm/LICENSE.txt` retains its MIT terms and
third-party derivation notices. `licenses/rust/source-notices.txt` preserves
leading attribution comments, including the CORE-MATH `cbrt` attribution
and the full Sun permission notice in `cbrtf`, and source origins for the
musl-derived generic math routines. These exports do not depend on whether
the final Swift executable drops individual archive sections.

The notices cover the attested build inputs, with conservative coverage for
the noted source and code generators. They do not reconstruct an exact
source-to-machine-code map after Rust LTO or assert redistribution approval.

[release]: https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.5
[build]: https://github.com/powersync-ja/powersync-sqlite-core/actions/runs/47821952682/job/146638423453
[lockfile]: https://github.com/powersync-ja/powersync-sqlite-core/blob/06ed37dfc14d0c013533f5acfaf2cd05e4cb4316/Cargo.lock
[sqlite]: https://github.com/powersync-ja/powersync-sqlite-core/tree/06ed37dfc14d0c013533f5acfaf2cd05e4cb4316/crates/sqlite_nostd/deps
