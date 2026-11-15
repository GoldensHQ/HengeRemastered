# rppairing-ios

On-device remote pairing for Built-in StikJIT on iOS 27+: the app plays the
"computer" in the device-initiated pairing flow. This is a C-ABI static library
(`libhusk_rppairing.a`) whose header is
[`ios/Henge/Native/HuskRPPairing.h`](../../ios/Henge/Native/HuskRPPairing.h).

## Provenance

Vendored verbatim from [Leviidev/Husk](https://github.com/Leviidev/Husk),
revision `afe83d45b31194c4cc9f7b3db7ec2c757db8346e`, path
`src/rppairing-ios/` (the same revision the old Bitrise build pinned).
It carries Husk's `SPDX-License-Identifier: GPL-2.0-or-later`, matching
Henge's own licence, so no relicensing is involved.

Keeping the source here is what lets a fresh Henge checkout build without a
Husk checkout. Only the crate is vendored; its Rust dependencies come from
crates.io at the versions pinned in `Cargo.lock`, and their notices are bundled
in `ios/Henge/Resources/legal/LICENSES-rppairing-crates.txt`.

## Build

`ios/scripts/build_deps.sh` does this, with `CARGO_TARGET_DIR` under
`build/ios-deps/` so no build output lands in this directory:

```sh
rustup target add aarch64-apple-ios
IPHONEOS_DEPLOYMENT_TARGET=17.0 \
CARGO_TARGET_DIR=... cargo build --release --locked --target aarch64-apple-ios
```

The crate name is `husk_rppairing`, so Cargo emits `libhusk_rppairing.a`, the
name `ios/project.yml` links. Do not rename it without updating that target
and the header's ABI note.

To regenerate the bundled third-party notices after changing `Cargo.lock`:

```sh
python3 third_party/rppairing-ios/notices.py \
    ios/Henge/Resources/legal/LICENSES-rppairing-crates.txt
```
