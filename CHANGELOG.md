# Changelog

Henge collects the fixes from the community forks of [Leviidev/Henge](https://github.com/Leviidev/Henge)
into one build, with a few additions, aimed above all at iPad (tested hardware: iPad Pro M4).
Every change keeps its original author in the git history.

## Unreleased

### Upstream fixes
- Installing macOS on an iPad Pro 13-inch (M5) no longer fails before the
  restore: the high address hold is given back when a virtual Mac starts, so
  the guest RAM has room to fit.
  — [Buyukcaglar](https://github.com/Buyukcaglar/Henge)
- GPU surfaces over 64 MB are read through their page-list directory, a device
  write into guest memory drops stale translations, and words with `0xfe` or
  `0xff` on top are undefined for the guest, so pixels are no longer translated
  as code (`signal 4 in translated code`).
  — [Elvis-Luo](https://github.com/Elvis-Luo/Henge)
- Every virtio mouse report states both axes, so the pointer no longer drifts
  while scrolling. — [Elvis-Luo](https://github.com/Elvis-Luo/Henge)
- The on-screen keyboard asks iOS for an ASCII-capable layout and adds a key to
  switch the Mac's input source, so typing works with a CJK iOS keyboard.
  — [Elvis-Luo](https://github.com/Elvis-Luo/Henge)

### Rosetta 2 (Intel Mac apps)
- The engine now emulates what macOS checks before it runs an x86_64 binary, and
  what Rosetta 2's translated code relies on: the AIDR bits for TSO and Apple's
  x86 flags, plus FEAT_AFP passed through from the host when it has it. Threads
  with `ACTLR_EL1.EnTSO` get total-store-order memory accesses, threads with
  `EnAPFLG` get x86's PF and AF in NZCV bits 26 and 27, and snapshots keep them.
  Intel apps still need an M4-family host (FEAT_AFP); elsewhere macOS keeps
  refusing x86_64 binaries. `tests/test_apf` covers the flag rules.
  — [Elvis-Luo](https://github.com/Elvis-Luo/Henge) (upstream PR #206); see
  `docs/rosetta.md`

### First build no longer needs Husk
- `ios/scripts/fetch_deps.sh` used to copy prebuilt libraries, StikJIT and the
  pairing library out of a built Husk checkout, and `Makefile`'s `IOS_DEPS`
  fell back to Husk's sysroot for libslirp's headers. A fresh checkout can now
  build with no Husk at all.
- New `ios/scripts/build_deps.sh` cross-compiles libffi, glib (+ proxy-libintl,
  pcre2) and libslirp from SHA-256-pinned upstream tarballs, builds
  `StikJIT.xcframework` from StikDebug/StikJIT via `ci/build-stikjit.sh`, and
  builds `libhusk_rppairing.a` from the vendored Rust crate in
  `third_party/rppairing-ios` (Husk `afe83d45`, GPL-2.0-or-later).
- `Makefile`'s `IOS_DEPS` defaults to `ios/deps`, with an `ios-check-deps`
  target and a clear error if the headers are missing. `ci/build-bitrise.sh`
  no longer clones Husk. Build products stay in `build/ios-deps/` and
  `ios/deps/`, both gitignored.

### Building on Linux
- `tools/xtool/` builds the app on Linux with xtool and a Darwin Swift SDK.
  `build-engine.sh` now stages the StikJIT placeholder itself: `ios/deps/` is
  gitignored, so a fresh checkout had nothing for `build_deps.sh`'s
  completeness check and fell through to `ci/build-stikjit.sh`, which needs
  `xcodebuild`. The placeholder is marked, so a Mac rebuilds the real
  framework, and `package_ipa.sh` refuses to package the fake one.
- The app icon is no longer missing from the Linux build:
  `tools/xtool/make_icon.py` flattens `Henge/AppIcon.icon`'s layers into
  `ios/xtool-build/AppIcon.png`, which `ios/xtool.yml` installs. It needs no
  Pillow or actool.
- `tools/xtool/check.py` and `.github/workflows/linux-checks.yml` catch drift
  between `ios/project.yml` and its xtool mirror (paths, `Info.plist`, glue
  sources, icon size, shim shebangs) on every push. The full build stays out
  of hosted CI: its SDK comes from `Xcode.xip`, an Apple-ID download.

### The walk cache
- `core/mmu.c` now keeps the page-table descriptor one level above the pages for
  the regions walked last (crate's walk cache), so a walk reads one descriptor
  instead of four. The walk-heavy shapes of `tests/test_fastmem` (every access a
  new page, 16.7M walks) got 20-26% faster on the Mac; the shapes that do not
  walk are unchanged. `HV_WALK_CACHE=0` turns it off, and the stats line says
  how many walks the cache served. It also has to serve a three-level walk:
  macOS gives the user half 39 bits, and the first device run (whose stats said
  `walk cache 0/s (0% hit)`) had a cache written for four levels only. With
  that fixed it served a million walks a second on the iPad at 83-90% hits.
- `docs/crate-port.md` says what crate's translator does that Henge's does not,
  what Henge already has, and what each remaining piece would cost.

### The code the blocks carry
- The device log says the blocks are 20 host words a guest instruction, and 61%
  of those words are the out-of-line part: the slow paths, the exits and the
  window check. The code cache fills up (1.5 GB, five times in 250 s), so every
  translation is dropped with it and the guest translates the same code again
  and again: 5-17% of the time is spent translating.
- The stats now say what fills the out-of-line part: the exits, the memory
  slow paths, the system calls, the system registers, the grouped accesses'
  copies and the window check, each as words a second and as a share.
- The `again: va` number counts a hash hit, not a retranslation (the bits are
  hashed, so a fresh address hits a set bit too). The stats print the floor
  under it now: the share of the bits that are set.
- The warm reclaim (the hot blocks put back after the code cache fills) had a
  ring of a thousand blocks: a second and a half of the guest's history,
  against a working set of millions. It holds 65536 now.
- `HV_FASTMEM_JIT=0` leaves the window check out of the translated code. The
  check is about twenty words in every memory access's slow path, and it can
  only serve the accesses inside the fastmem window: on the iPad the window
  covered a region the guest hardly used (a few thousand fills in a whole run
  against 338 thousand TLB misses a second), so the checks were code for
  nothing. The C side (`hv_tlb_refill`) still serves the same window from the
  same map, so a miss on a verified granule still skips the page walk; only
  the helper call is back. Measured on the device: 20.5 host words a guest
  instruction with the check, 15.9 without -- a fifth of the code, and a fifth
  longer before the 1.5 GB region fills and the guest starts translating
  again. Where the window covers everything (the `tests/test_fastmem` shapes)
  the check is worth 3.6x, so the engine's own default stays on.
- The app has a switch for it (Settings > Performance > "Window check in the
  JIT code"), off by default now, so the A/B needs no file and no rebuild: it
  applies the next time a Mac starts.
- The branch cache's salt is per address space, so its entries for the shared
  region (the dyld shared cache) are thrown away on every process switch and
  made again: 172K of the 180K light fills a second are there. One salt for
  the whole region would serve them all, but only if the guest maps the region
  the same way in every process. The pages of the region are watched as they
  are filled now, and the stats say how often two address spaces mapped the
  same page to the same physical page, or to another one: on the device 13% of
  the cross-process observations found another one, so the region is *not* the
  same everywhere and the idea is off the table.

### The memory slow path, shared
- `HV_INLINE_SLOW=0` moves the whole memory slow path -- the exact recheck,
  the light TLB refill and the helper call -- into one copy in the host
  (`hv_slow_thunk` in `host/enter.S`), and leaves each memory access a site of
  eight words instead of fourteen or fifteen. The site passes the address in
  x6, the guest's x30 saved in the CPU and the helper's info in the block's
  pool; the stub uses only x6, x7 and x15 (the guest's own x6, x7 and x15 live
  in the CPU, so the host's are free), computes the TLB entry's address itself
  (it wants the table-major layout, the default) and comes back by branching to
  one of the site's three returns: the access is done, it is safe to run
  inline, or the TLB was refilled and it runs from its start.
- AArch64's `BLR` writes the return address to X30 and nothing else -- it does
  not push on the stack, and the stack *is* the guest's, since blocks run with
  SP the guest's SP. The first stub popped a return address that had never been
  pushed, which moved the guest's SP by 16 bytes per slow path;
  `tests/test_mem` caught it (`pairs`, `simd_mem` and `epilogue`: an SP 16 or
  32 bytes too high, and the registers read from it wrong).
- Measured on the Mac (`tests/test_bench`, translated host words): 877 words
  inline against **833** with the shared path (the window check left out), and
  757 against **713** with the branch lookup shared too, so 5% and 6% of the
  code.
- The first device A/B of it (the log of 2026-11-29, the switch on, against the
  same run with it off) measured nothing: the same 12.7 host words a guest
  instruction, the same cold-part shares sample by sample. The knob is set, but
  the shared stub asks for the exact recheck, and the device's "Smaller JIT
  blocks" switch turns that off: the recheck is the piece the sharing pays for,
  so with it off there is nothing to share. The stats' pieces line says so: a
  memory slow path is 7.5 words a site on the device, where the inline site
  with the recheck would be about fourteen and the shared one eight.
- The way to use it is the recheck on *and* the shared stub on. The bench's
  three-way numbers: 809 host words with the recheck off, 877 with it on and
  inline, **833** with it on and shared -- so the exact recheck costs 68 words
  inline and 24 shared, and the shared path is 5% of the code (44 words). The
  accesses in a granule's last 15 bytes then run inline (about 21K of them a
  second on the device, against the helper otherwise).
- **The writeback forms do not share.** `4fb493b` also gave the sites with no
  refill flags to the stub (`stp`/`ldp ... [sp,#-N]!` and the rest, whose base
  register the block updates after the access). `tests/test_mem` passes every
  mode with it; on the iPad the macOS guest dies before initproc starts --
  `undefined: pc ... insn e7ffdeff`, a pool word reached as code. The flags
  the stub reads (the TLB table, the read/write tag, the access's size) are
  zero for those sites, so it rechecked them as a 1-byte EL0 read: a 16-byte
  store in a page's last bytes "fit" and ran inline across the page with the
  old page's addend, and a store to a read-only page skipped its permission
  fault. macOS booted to `CS_KILLED initproc failed to start --
  ... CODESIGNING_EXIT_REASON_INVALID_PAGE`. Nothing local reproduces it, so
  the condition is back to `refill` only, the writeback-handling half of the
  stub is unused by real guests, and giving the stub its own recheck flags is
  what would make them shareable. `tests/test_mem`'s writeback-only program
  checks that they emit no shared sites (and a plain one still does), so the
  policy cannot regress silently.
- The app has the switch (Settings > Performance > "One shared memory slow
  path (experimental)", off by default, so it can be A/B'd with no file and no
  rebuild) and the engine's own default stays the inline path. See
  `docs/crate-port.md`.

### The identity scan and teardown
- The device-tree identity scan runs on its own thread and reads guest RAM.
  Teardown now stops it and waits for its pass before the board unmaps that
  RAM. A guest that panicked before its first GPU frame never reached the
  first-frame `hv_dt_fixup_stop`, so the detached thread read RAM after the
  `munmap` and Henge died with SIGSEGV in `hv_dt_fixup_poll` -- turning every
  early guest panic into a host crash. `tests/test_dt_fixup` takes the page
  protection away after the join to keep it that way.

### What the device log of 2026-11-29 says about the code

A whole guest session on an iPad (build `f5992ff`, the app's defaults: the
window check out of the code, the warm reclaim on, the memory slow path
inline), the first of it with the shared slow path to compare against:

- **12.7 host words a guest instruction** (inline 40%, out of line 46%,
  literals 14%), stable through eight minutes of a guest at the desktop,
  against 15.9 in the log of 2026-11-16 (same switches, older build) and 20.5
  with the window check in the code.
- What fills the cold part, now that the branch lookups have their own line:
  exits 13%, memory 40%, branch lookups 48% -- and window checks 0%, so the
  switch does what it says on the device too.
- The walk cache serves 0.4-1.1M walks a second at 85-96% hit; the TLB misses
  are mostly the kernel's (el1 empty 140K/s against el0 empty 37K/s), and the
  slow memory path is mostly MMIO (152K/s of 314K/s).
- The code cache holds 1500 MB of the 1.5 GB region at 52 s, the first full
  flush comes at ~58 s, and the ones after it at ~139 s, ~98 s and ~57 s.
- The warm reclaim puts back 39707 hot blocks after the first flush and about
  64000 after each later one.
- The new floor under `again: va` (the hash's own collisions) says how much of
  it is avoidable: at the desktop it is 8% early in the run and 45% later,
  while `again: va` itself runs at 74-92% -- the rest is the flush fallout,
  which is what the smaller code is meant to shrink.

### The screen is a Magic Trackpad 2
- The session's trackpad is no longer a relative mouse: the engine presents it to the Mac as
  a Magic Trackpad 2 (Apple's vendor multitouch format) on the xHCI USB bus, so the guest's
  own multitouch engine does the pointing and gestures: two-finger scroll, three-finger
  swipes for Spaces, Mission Control and App Exposé, two-finger taps for right-click, and so
  on. Settings > Trackpad picks the input mode: the touchscreen itself, or the volume buttons.
- **Touchscreen mode**: a quick tap is a left click, a quick two-finger tap is a right click,
  and touching then holding presses the button down so moving drags.
- **Volume-button mode** (iPhone): up is left click, down is right click (or swap them), and
  the surface only points and gestures. Settings offers three ways to read the buttons:
  *delay hold* (wait to detect a hold, so the click lags), *tap then drag* (click at once,
  then press down if still held), and *camera intercept* (true press/release via the camera;
  it always runs a frame stream, which the capture interaction needs, so the camera stays on).
- The session controls are now shown with a four-finger tap, leaving three fingers free for
  the Mac's own gestures.
- `devices/xhci.c` generalises the xHCI host to two USB devices (the keyboard and the
  trackpad). The report format follows the Linux kernel's `hid-magicmouse` MT2 support and
  VoodooInput's Magic Trackpad II emulation.

## 0.2.0 (100)

Based on upstream `main` at b744a78.

### Display colour
- macOS no longer looks pale: the half-float display surface is shown as WindowServer wrote it
  instead of being sRGB-encoded a second time. Colour probe for diagnosis (`HV_COLOR_PROBE`).
  — [hungbenjamin402](https://github.com/hungbenjamin402/Henge)
- Colour matching for the iPad's P3 panel (the Mac's frames are tagged sRGB), with live
  *Color matching*, *Linear color conversion* and *Brightness* controls in the session's Details.
  — [sonnx0868](https://github.com/sonnx0868/Henge)

### iPad, Magic Keyboard and trackpad
- Magic Keyboard scrolling calibrated, smoother input, and the device's thermal state in Details.
- Smaller, sharper pointer on iPad, with a size and a sharp-edges setting.
- Video planes copied through the IOSurface's real layout.
  — all three: [sonnx0868](https://github.com/sonnx0868/Henge)
- iPadOS's own hide-keyboard key ends typing, so the Mac takes the full screen again.
  — [gavinnolan](https://github.com/gavinnolan/Henge)
- Screen modes for a Mac on iPad: *Retina* (every pixel of the panel, at 2x), *Performance*
  (about 30% fewer pixels), *Fit this iPad* and *16:9*. Retina is opt-in: it costs a lot of
  emulated GPU work.
  — Retina from [AdamLovattDevOps](https://github.com/AdamLovattDevOps/Henge), Performance from sonnx0868
- 120 Hz ProMotion support, 4 GB default memory on 8 GB iPads, sampling profiler and GPU
  trace/shader dump tools. — [AdamLovattDevOps](https://github.com/AdamLovattDevOps/Henge)

### External display
- A Mac on an external display before iOS 27 too (iOS 17–26), the picture coming back to the
  device when the monitor is unplugged, and unplugging one display no longer freezes the others.
  — [hungbenjamin402](https://github.com/hungbenjamin402/Henge)

### JIT
- At launch, LocalDevVPN is connected first when it is off.
  — [braedonsaunders](https://github.com/braedonsaunders/Henge) (upstream PR #3)
- JIT on cellular: explains the failure and retries instead of blaming LocalDevVPN.
- Personal (free) teams can sign the app: `HENGE_ENTITLEMENTS`.
  — both: [hungbenjamin402](https://github.com/hungbenjamin402/Henge)

### Additions
- **About This Mac can report the device Henge runs on**: a per-Mac *About This Mac*
  setting makes the Mac say it is this iPhone/iPad, with its chip (the config region's
  SoC name) and its name (a boot-time fixup of the firmware's Apple ADT device tree,
  `host/dt_fixup.c`; nothing on disk is patched). A second toggle also reports a model
  identifier so the guest shows a matching icon: the real one when the guest macOS
  knows it, else the newest equivalent it recognises — an iPhone 18 Pro Max on Sequoia
  reports iPhone17,2 (the 16 Pro Max) while the name stays "iPhone 18 Pro Max"
  (`DeviceIdentity.swift`, `make test-identity`).
  CLI: `--soc-name`, `--product-name`, `--model-id`, `--serial`, `--model`.
- **Performance settings** (Settings → Performance), applied each time a Mac starts:
  - *Mac refresh rate*: 60 Hz by default. Every frame is emulated and replayed, so 120 Hz
    halves the CPU left to apps; 120 Hz stays available.
  - *Faster disk writes* (on): `F_BARRIERFSYNC` instead of a full `fsync`.
  - *Quicker wake from idle* (off): an idle CPU watches for work for 50 µs before sleeping.
  - *Superblocks (experimental)* (off): translated code runs on past conditional branches.
  - `Documents/henge-env.txt` still overrides everything.
- **Hide the session controls**: a button left of Keyboard hides the bar over the Mac; a
  four-finger tap brings it back (a hint says so the first three times). iPadOS's own
  three-finger undo/copy/paste bar is turned off inside the session so it doesn't interfere.
- Merges kept the Xcode 26 build: the built-in StikJIT helper and the Liquid Glass icon stay
  (the m4 fork's Xcode 16 changes, which remove them, are left out).
- Display name back to *Henge*; version 0.2.0 (100) so sideloading stores treat it as an update.

### Engine tests and benchmarks
- `make test-engine` builds and runs the instruction/block tests without `make all`
  (no host emulator or restore stack), and `make bench` times the benchmark shapes
  natively and through the JIT and prints the translated code size.
- `.github/workflows/engine-tests.yml` runs both on an arm64 macOS runner, manually:
  once with the default inline indirect-branch lookup and once with `HV_INLINE_IJC=0`.
- `HV_INLINE_IJC=0` branches to one shared `hv_ijc_site_thunk` instead of emitting
  the ~21-word indirect-branch lookup at every site. On the engine benchmark it
  makes the translated code 12% smaller in all (845 host words against 965; 22%
  on a loop that calls through `BR`), at the cost of a longer hit path: that
  loop ran 7-10% slower through the JIT, while the shapes without indirect
  branches moved by a few percent either way, which is the runner's noise. The
  default stays inline until this is measured on a device.

### Not included
- `HV_GROUPS` (grouped memory accesses): upstream measured it no faster and it fills the JIT
  region sooner.

## Building

As described in the README: Xcode 26, `xcodegen`, `meson`, `ninja`, `pkg-config`,
`cmake` and `rustup` with the `aarch64-apple-ios` target. The script
`ios/scripts/fetch_deps.sh` builds all iOS dependencies from pinned upstream
sources and the vendored Rust pairing crate; no Husk checkout is needed.
