# Building Henge for iOS on Linux with xtool

This directory turns Henge's Mac-first iOS build into something that runs on
Linux, using [xtool](https://xtool.sh) (a cross-platform Xcode replacement)
and the Darwin Swift SDK that `xtool sdk install` provides. Nothing here
modifies the project's own build files; it is a shim + orchestration layer
around them.

The Swift app, the C/ObjC/asm glue, the engine (`make ios-lib`), the restore
stack (`tools/build_ios_restore.sh`) and the C dependencies
(`ios/scripts/build_deps.sh`) all build locally. The one thing that does not
is StikJIT (needs `xcodebuild`), see "StikJIT" below.

## One-time setup

```bash
# Toolchain: Swift 6.4 (swift.org) plus xtool's Darwin SDK. The SDK is derived
# from Xcode.xip; downloading Xcode.xip needs an Apple ID, but installing the
# SDK itself does not (xtool sdk install PATH/TO/Xcode.xip). This is the one
# input a fresh Linux machine cannot fetch for itself.
xtool setup                 # or: xtool sdk install --slim PATH/TO/Xcode.xip

# Rust iOS standard library
rustup target add aarch64-apple-ios

# Local helpers the project's scripts assume from macOS: meson (pure python,
# in a venv). The two zsh scripts are run with bash instead — build-engine.sh
# copies them CR-stripped (the repo carries CRLF) and rewrites the one zsh
# parameter modifier they use.
python3 -m venv build/tools/venv && build/tools/venv/bin/pip install meson
```

`.gitattributes` pins the files this build runs (this directory, the SwiftPM
package, `tl/shim/tools/hk_symbols.sh`) to LF: a CRLF shebang is "bad
interpreter" to the kernel. The rest of the repo keeps its CRLF.

`xtool setup` / `xtool auth` needs an Apple ID the first time you want to
**sign**; a plain `xtool dev build` without `--sign` works without it.

## Build

One command does everything — preflight checks, the fixable setup steps, the
project's consistency check, and the build itself:

```bash
./tools/xtool/build.sh                 # -> ios/xtool/Henge.app
./tools/xtool/build.sh --ipa           # release .ipa (ad-hoc signed)
./tools/xtool/build.sh --ipa --sign    # device-signed .ipa (needs `xtool auth`)
./tools/xtool/build.sh --ipa --sign --install   # ... then install to the phone
./tools/xtool/build.sh --preflight     # checks + setup repairs only
```

`--ipa`/`--sign` only change what `xtool dev build` outputs; installing to a
device is xtool's separate `xtool install` command, which `--install` chains
after the build (it implies `--ipa` and requires `--sign`).

It repairs what needs no root (meson venv, `rustup target add
aarch64-apple-ios`, the flattened icon PNG), reports what it cannot fix (a
missing xtool, Swift toolchain or Darwin SDK) with the exact command, then
hands over to build-engine.sh. Any other argument (`--native`, `--merge`,
`--sync`, xtool's own flags) is forwarded to it.

The individual stages, if you want them separately:

```bash
source tools/xtool/env.sh
./tools/xtool/build-engine.sh            # deps + engine + merge + app
./tools/xtool/build-engine.sh --native   # just the native side
./tools/xtool/build-engine.sh --merge    # just re-merge the archives
( cd ios && xtool dev build )            # just the app
```

Output: `ios/xtool/Henge.app` (or `Henge.ipa` with `xtool dev build -c
release -i`, from `ios/`).

## What env.sh sets up

- **PATH shims** (`tools/xtool/shims/`) ahead of everything else:
  - `xcrun` — maps `--show-sdk-path`, `--find clang|libtool|ar|...` and the
    direct `xcrun --sdk <sdk> clang|libtool ...` calls in the Makefile and the
    scripts onto Swiftly's clang/llvm-binutils. Direct clang calls get a
    `--target` + `-isysroot` injected (Linux clang has no darwin default) plus
    `--ld-path` pointing at xtool's Linux-native `ld64.lld` (Swiftly's own
    `ld64.lld` cannot link Mach-O) and, for link steps, the explicit
    `-platform_version`/`-arch` that this ld requires. `libtool -static`
    becomes `llvm-ar rcs` with duplicate basenames renamed.
  - `sysctl` — `sysctl -n hw.ncpu` -> `nproc` (build_deps.sh reads it).
  - No-op shims — `xcodegen` (build_deps.sh's tool check wants it on PATH;
    only the skipped StikJIT stage would use it), `codesign`/`xattr` (the
    Makefile signs Mac-side binaries; unsigned is fine for what iOS ships),
    `ditto` (-> `cp -R`), `hdiutil` (fails loudly; tl-samples.dmg is skipped).
    They are separate scripts rather than links to one no-op, so the tree
    survives a checkout that does not support symlinks.
  - `clang-darwin`/`clang++-darwin` — what `xcrun --find clang` returns:
    clang with `--ld-path` baked in, so CC/CXX held by autotools/meson/cmake
    link against the right linker.
- **SDK paths**: `IOS_SDK`, `MACOS_SDK` (resolved symlinks inside the darwin
  artifact bundle), `SDKROOT`.
- **Cross-compilation env for cmake and cc-rs** (`CC`, `CFLAGS`,
  `CC_aarch64_apple_ios`, `AR_aarch64_apple_ios`, ...) — the pattern proven by
  GoldenNugget-mobile's build-airlift-ffi-ios.sh.
- **Local tools on PATH**: the meson venv.

## What build-engine.sh does

0. Syncs the two symlink farms the SwiftPM targets build from:
   `ios/xtool-src/` (every Swift file under `ios/Henge` plus the JIT helper's
   shared `HengeJITMessages.swift`) and `ios/xtool-glue/` (`Henge/Native/*`
   plus the `-ObjC` carrier). SwiftPM silently drops sources outside a
   target's path, and the farms live outside `ios/Henge` so the xcodegen build
   never sees them. Regenerated from scratch every run, so new sources are
   picked up automatically.
1. Copies `ios/scripts/build_deps.sh` and `tools/build_ios_restore.sh` into
   `build/xtool/` **CR-stripped** — the repo carries CRLF line endings and
   neither bash nor zsh accept them (the Makefile needs no copy: GNU make 4.4+
   strips CR itself). The copies compute `ROOT` from `$0`, so running them from
   `build/xtool/` keeps every repo path correct. `build_deps.sh` is already
   bash-compatible; `build_ios_restore.sh` gets its single zsh parameter
   modifier (`${f:h}`) rewritten to `$(dirname "$f")`.
2. Runs them in order (deps, `make ios-lib build/henge-agent.gz`, restore
   stack).
3. Merges `libhengevm.a` + `libhengerestore.a` + `libhengetl.a` + the six C
   dependency archives into `ios/xtool-build/HengeEngine.xcframework` — the
   binary target the app links (`-lHengeEngine` lands on the final link line).
4. Regenerates `ios/xtool-build/linkopts.c`, the `-ObjC` carrier (see
   "The `-ObjC` carrier" below).
5. Runs `xtool dev build` from `ios/` (the SwiftPM package root), with
   `SDKROOT`/`CC`/`CFLAGS` etc. unset — those exports are for the native
   scripts and would poison the manifest compilation of xtool's throwaway
   package.

## The linker flags

`ios/project.yml` passes its `OTHER_LDFLAGS` to Xcode:

    -lhengevm -lhengerestore -lz -lslirp -lglib-2.0 -lintl -lpcre2-8
    -liconv -lresolv -lcompression -lhengetl -ObjC -lbz2 -lhusk_rppairing
    -framework Metal -framework IOSurface ... (ten frameworks)

xtool links the app from its own throwaway manifest (`ios/xtool/.xtool-tmp`),
but the flags still reach the linker:

- **The engine libraries** (`-lhengevm`, `-lhengerestore`, `-lhengetl`,
  `-lslirp`, `-lglib-2.0`, `-lintl`, `-lpcre2-8`, `-lhusk_rppairing`) need no
  flag: they are all merged into `libHengeEngine.a`, which SwiftPM puts on the
  final link line as `-lHengeEngine` (the binary target).
- **The system libraries** (`-lz`, `-lbz2`, `-liconv`, `-lresolv`,
  `-lcompression`) are `linkerSettings` of the `Henge` target in
  `ios/Package.swift` — SwiftPM passes a target's linker settings on to the
  link of every product that includes it, the throwaway executable included.
  They *must* be on the command line: as `LC_LINKER_OPTION` entries (the
  other obvious route) ld64 loads them, but too late to bind the engine
  archive's references — the link then fails with `undefined symbol: gzopen`
  and friends.
- **The frameworks** need no flag either: Swift's own imports autolink them
  (swiftc emits `LC_LINKER_OPTION` entries for them itself).
- **`-ObjC` has no linker equivalent.** It is replaced by the carrier below.

## The `-ObjC` carrier

`-ObjC` makes the linker load *every* member of the archives, so the AppKit
shim's Objective-C classes survive into the binary and `objc_getClass` finds
them at run time. There is no `LC_LINKER_OPTION` spelling for it, so
`tools/xtool/build-engine.sh` generates `ios/xtool-build/linkopts.c` (symlinked
into the glue farm):

    __asm__(
        ".section __DATA,__henge_objc,regular,no_dead_strip\n"
        ".p2align 3\n"
        ".quad _OBJC_CLASS_$_HKColor\n"
        ...
    );

A strong reference to every `_OBJC_CLASS_$_`/`_OBJC_CATEGORY_$_` symbol of the
merged archive (91 of them). The linker has to load the archive members that
define them, which is exactly `-ObjC`'s job; the `no_dead_strip` section keeps
the references (and with them the classes) alive in release builds.

The carrier is a **C file, not a `.S` file**: SwiftPM links this app with LTO
(`-object_path_lto`), so the final link receives only the merged LTO object and
the link-file list comes out empty. Plain object files never reach the linker,
so their load commands are silently lost. Module-level asm is part of the
bitcode and survives into the linked object.

Keep the list in step with `project.yml`.

## The SwiftPM package (ios/Package.swift)

xtool builds SwiftPM packages, not xcodegen projects — `ios/project.yml` stays
the source of truth for Xcode/macOS; `ios/Package.swift` mirrors it:

- One library product (`Henge`) = the app binary; `ios/xtool.yml` describes
  the bundle (bundle ID `com.goldenshq.henge`, the literal `Info.plist`,
  entitlements, resources). The product name IS the executable name and has to
  agree with `CFBundleExecutable`.
- The two targets are the symlink farms `ios/xtool-src/` (Swift) and
  `ios/xtool-glue/` (C/ObjC/asm), regenerated by `build-engine.sh --sync`.
  SwiftPM rejects mixed Swift/C targets, so the app's Native glue is a
  separate `HengeGlue` target; the Swift target reaches those headers through
  `-import-objc-header`, mirroring `project.yml`'s
  `SWIFT_OBJC_BRIDGING_HEADER`.
- All `-I`/`-import-objc-header` flags are **absolute**
  (`Context.packageDirectory`): the build runs from xtool's throwaway package
  (`ios/xtool/.xtool-tmp`), not this one. Target/source paths stay relative
  (SwiftPM requires them inside the package root). The glue sources' relative
  includes (`../../../tl/...`) resolve against the symlink's directory, so
  `tl/dmg`, `tl/loader` and `tl/shim/appkit` are on the `-I` list too.
- Nothing in `ios/Henge/` is compiled in place, so the asset catalog
  (`Assets.xcassets`) and the Icon Composer document (`AppIcon.icon`) never
  reach SwiftPM: it would try to compile them with actool, an arm64 macOS
  binary that cannot run on Linux (neither is needed here — the catalog is
  empty and the icon is a macOS/Xcode feature; see "No app icon").
- `xtool-build/linkopts.c` (symlinked into the glue farm) is the `-ObjC`
  replacement — see "The `-ObjC` carrier" above.
- `Info.plist` (`xtool-build/Info.plist`) is a **literal copy** of
  `ios/Henge/Info.plist` with the `$(EXECUTABLE_NAME)`-style build-setting
  placeholders resolved (`Henge`, `com.goldenshq.henge`, ...) because xtool does not
  run xcodebuild's preprocessor. Keep it in step when the original changes.
- Resources: `henge-jit.js`, `legal/`, `build/henge-agent.gz` — copied to the
  bundle root, like the project.yml post-build scripts do. `tl-samples.dmg`
  needs `hdiutil` and is skipped (`MacApps.swift` handles its absence).

## StikJIT

`build-engine.sh` stages a **marked** placeholder in
`ios/deps/StikJIT.xcframework/` when there is no `xcodebuild` (Linux), so
`build_deps.sh`'s completeness check passes. The marker is
`.henge-placeholder`; `fetch_deps.sh` and `build_deps.sh` treat it as
incomplete when `xcodebuild` exists, so a Mac rebuilds the real framework, and
`package_ipa.sh` refuses to package the fake one. A prebuilt StikJIT 1.9.0
framework dropped in by hand is never overwritten.

Consequences on device: the built-in JIT helper extension is absent — JIT
comes from StikDebug, TrollStore, a jailbreak or LocalDevVPN instead, and the
app's "Built-in StikJIT" screens will report StikJIT missing. The
`HengeJITHelper` appex itself is not built (xtool 1.x has no appex target
support for this kind of extension); `HengeJITMessages.swift` compiles into
the app target regardless.

## App icon

`Henge/AppIcon.icon` is an Icon Composer document, and actool (which renders
it) is a macOS binary. `ios/xtool-build/AppIcon.png` is a 1024x1024 PNG
flattened from the document's own layers — l1 behind l0, over its gradient
fill — by `tools/xtool/make_icon.py` (stdlib only, no Pillow). `ios/xtool.yml`
sets `iconPath` to it. Re-run the script after changing the icon document:

```bash
python3 tools/xtool/make_icon.py           # rewrite the PNG
python3 tools/xtool/make_icon.py --check   # pixel comparison, used by CI
```

The check compares decoded pixels rather than file bytes, because zlib's
compressed output differs between versions (the same image can be 43445 bytes
on Ubuntu and 43464 on Fedora).

## Checks and CI

`python3 tools/xtool/check.py` needs no SDK or toolchain: it checks that the
paths in `ios/xtool.yml` exist, that `ios/xtool-build/Info.plist` still matches
`ios/Henge/Info.plist` once build settings are resolved, that `Package.swift`
lists every glue source in `ios/Henge/Native`, that the flattened icon is
1024x1024, and that the shims are executable with LF shebangs. It also catches
a new glue file that was not added to the manifest. Run it before a build, or
let `.github/workflows/linux-checks.yml` run it on every push (it also checks
shell/Python syntax and compares the icon's pixels to prove it is in step).

The full build is intentionally not in hosted CI: xtool builds its Darwin SDK
from `Xcode.xip`, which an Apple-ID download on a Mac or a locally seeded
`~/.swiftpm/swift-sdks` artifact has to provide. To add it as a manual job,
seed that directory from a cache/release asset and run the `Build` section
above after installing Swift 6.4, xtool, rustup with `aarch64-apple-ios`, and
meson/ninja/pkg-config/cmake.

## Known limits

- No code signing here: `xtool dev build` (no `--sign`) produces an ad-hoc
  signed `.app` (entitlements applied, no identity). For device installs sign
  with `xtool dev build --sign -i` after `xtool auth` (entitlement capability
  handling for `increased-memory-limit`/`extended-virtual-addressing` may
  require a paid account or fall back to personal-team entitlements — use
  `ios/Henge/Henge.personal.entitlements` by pointing `entitlementsPath` at
  it).
- `make test` and the Mac-side test binaries are not part of this flow.
- First `xtool dev build` builds the whole Swift module graph for the iOS SDK
  and takes a while; later builds are incremental.
