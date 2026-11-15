#!/usr/bin/env bash
# Build Henge's unsigned, ad-hoc-signed IPA on a Bitrise macOS/Xcode stack.
# SideStore or AltStore re-signs the IPA when installing it on the iPad.
#
# First build is self-contained: ios/scripts/fetch_deps.sh cross-compiles the
# iOS libraries from pinned upstream tarballs, builds StikJIT from its own
# upstream, and builds the vendored Rust pairing crate. No Husk checkout.
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1

HENGE_ROOT="${BITRISE_SOURCE_DIR:?Bitrise must set BITRISE_SOURCE_DIR}"

missing=()
for tool in meson ninja pkg-config xcodegen cmake python3; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if ((${#missing[@]})); then
    brew install "${missing[@]}"
fi

if ! command -v rustup >/dev/null 2>&1; then
    brew install rustup
    export PATH="$(brew --prefix rustup)/bin:$PATH"
fi
export PATH="$HOME/.cargo/bin:$PATH"
rustup default stable
rustup target add aarch64-apple-ios

cd "$HENGE_ROOT"
./ios/scripts/fetch_deps.sh
./tools/build_ios_restore.sh
make ios-lib
mkdir -p "$HOME/Desktop"
./ios/scripts/package_ipa.sh

mkdir -p "${BITRISE_DEPLOY_DIR:?Bitrise must set BITRISE_DEPLOY_DIR}"
# The IPA is intentionally ad-hoc-signed, without embedded.mobileprovision.
# Bitrise's deploy step treats an .ipa as an installable artifact and rejects it
# without a provisioning profile. Wrap it so it is uploaded as a generic file;
# users extract the IPA and let SideStore or AltStore re-sign it.
( cd "$HOME/Desktop" && zip -0 -q "$BITRISE_DEPLOY_DIR/Henge-color-fix-unsigned.zip" Henge.ipa )
