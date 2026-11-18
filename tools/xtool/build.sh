#!/usr/bin/env bash
# All-in-one build of Henge for iOS with xtool, on Linux.
#
# A preflight wrapper around tools/xtool/build-engine.sh: it checks the
# toolchain (xtool, Swift, the Darwin SDK, rust, meson, cmake, ...), repairs
# what is repairable without root (meson venv, rustup target, the app icon
# PNG), runs the project's consistency check, and then hands the real work to
# build-engine.sh — which orchestrates the project's own build files (deps,
# engine, merge, `xtool dev build`).
#
# The one input a fresh machine cannot fetch for itself is the Darwin SDK:
# `xtool sdk install` derives it from Xcode.xip, which needs an Apple ID to
# download. The preflight says so with the exact command instead of guessing.
#
# Usage:
#   tools/xtool/build.sh                 # preflight + full build -> ios/xtool/Henge.app
#   tools/xtool/build.sh --ipa           # ... as a release .ipa (ad-hoc signed)
#   tools/xtool/build.sh --ipa --sign    # ... device-signed (needs `xtool auth` first)
#   tools/xtool/build.sh --ipa --sign --install   # ... then install to a connected device
#   tools/xtool/build.sh --preflight     # checks + repairs only, no build
#   tools/xtool/build.sh --no-check      # skip tools/xtool/check.py
#   tools/xtool/build.sh --no-icon       # skip regenerating xtool-build/AppIcon.png
#
# Everything else is forwarded: build-engine.sh's --native/--merge/--sync, and
# xtool dev build's own flags (-c release, -i, --sign, ...).

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

SWIFT_BIN="${XTOOL_SHIM_SWIFT_BIN:-$HOME/.local/share/swiftly/bin}"
XTOOL_SDK_BUNDLE="${XTOOL_SDK_BUNDLE:-$HOME/.swiftpm/swift-sdks/darwin.artifactbundle}"
IOS_SDK="$XTOOL_SDK_BUNDLE/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
VENV="$ROOT/build/tools/venv"

# The cross-compilation exports of env.sh are set by build-engine.sh itself;
# nothing here needs them before that (check.py and make_icon.py are pure
# python). SWIFT_BIN only names where Swift lives for the error messages.

have() { command -v "$1" >/dev/null 2>&1; }

PREFLIGHT_ONLY=0
RUN_CHECK=1
RUN_ICON=1
IPA=0
INSTALL=0
forward=()

while [ $# -gt 0 ]; do
    case "$1" in
        --preflight) PREFLIGHT_ONLY=1 ;;
        --no-check)  RUN_CHECK=0 ;;
        --no-icon)   RUN_ICON=0 ;;
        --ipa)       IPA=1 ;;
        --install)   INSTALL=1 ;;
        *)           forward+=("$1") ;;
    esac
    shift
done

# Installing needs an .ipa: `xtool install` takes an ipa path, and an unsigned
# one will not go onto a device. --install therefore implies --ipa, and
# --sign is required (xtool auth must have been run once beforehand).
if [ "$INSTALL" = 1 ]; then
    IPA=1
    case " ${forward[*]-} " in
        *" --sign "*|*" -s "*) ;;
        *)
            echo "build.sh: --install needs a signed ipa; add --sign (after \`xtool auth\`)." >&2
            exit 1
            ;;
    esac
fi

# build-engine.sh forwards everything to `xtool dev build`; --ipa is this
# script's shorthand for the release+ipa spelling the README documents.
if [ "$IPA" = 1 ]; then
    forward+=(-c release -i)
fi

# --- 1. Plain tools -----------------------------------------------------------
# What build_deps.sh (line 61) and build_ios_restore.sh expect on PATH. Only
# reported: installing them is a distro/homebrew decision this script stays
# out of.
missing=()
for t in python3 git curl tar patch pkg-config cmake ninja make shasum cargo rustc; do
    have "$t" || missing+=("$t")
done
if [ ${#missing[@]} -gt 0 ]; then
    echo "build.sh: missing tools: ${missing[*]}" >&2
    echo "  Debian/Ubuntu:  sudo apt-get install ${missing[*]}" >&2
    echo "  (shasum comes with perl on Debian; cargo/rustc via rustup)" >&2
    exit 1
fi

# --- 2. Swift toolchain (swiftly) --------------------------------------------
# clang, llvm-ar, llvm-nm and the SDK's ld64.lld all come from the same
# toolchain: without it nothing else can even be diagnosed.
if [ ! -x "$SWIFT_BIN/swift" ]; then
    echo "build.sh: no Swift toolchain at $SWIFT_BIN" >&2
    echo "  Install swiftly + Swift 6.x, or point XTOOL_SHIM_SWIFT_BIN at it:" >&2
    echo "    curl -fsSL https://www.swift.org/install/scripts/swiftly-install.sh | bash" >&2
    exit 1
fi
if [ ! -x "$SWIFT_BIN/llvm-nm" ]; then
    echo "build.sh: $SWIFT_BIN/llvm-nm is missing (needed by the -ObjC carrier)" >&2
    exit 1
fi

# --- 3. xtool ----------------------------------------------------------------
have xtool || {
    echo "build.sh: xtool is not on PATH (https://xtool.sh)" >&2
    echo "  Build from source with the Swift toolchain, see the xtool README." >&2
    exit 1
}

# --- 4. Darwin SDK ------------------------------------------------------------
# xtool builds it from Xcode.xip; the .xip itself needs an Apple ID to fetch.
if [ ! -d "$IOS_SDK" ]; then
    echo "build.sh: no iPhoneOS.sdk under $XTOOL_SDK_BUNDLE" >&2
    echo "  Provide Xcode.xip, then:" >&2
    echo "    xtool setup                      # also wires up auth" >&2
    echo "    xtool sdk install --slim PATH/TO/Xcode.xip" >&2
    exit 1
fi

# --- 5. Repairs ---------------------------------------------------------------

# meson for the glib/libslirp cross builds (README one-time setup, step 3).
if [ ! -x "$VENV/bin/meson" ]; then
    echo "=== 0a. meson venv (build/tools/venv) ==="
    mkdir -p "$(dirname "$VENV")"
    python3 -m venv "$VENV"
    "$VENV/bin/pip" --quiet install meson
fi

# The Rust iOS standard library for the rppairing crate (cc-rs target).
if have rustup && ! rustup target list --installed 2>/dev/null | grep -qx aarch64-apple-ios; then
    echo "=== 0b. rustup target add aarch64-apple-ios ==="
    rustup target add aarch64-apple-ios
fi

# The icon: actool cannot run here, so make_icon.py flattens AppIcon.icon into
# the PNG that ios/xtool.yml points at. Cheap; regenerated unless asked not to.
if [ "$RUN_ICON" = 1 ]; then
    echo "=== 0c. App icon (make_icon.py) ==="
    python3 "$ROOT/tools/xtool/make_icon.py"
fi

# --- 6. Project consistency check ---------------------------------------------
# Needs no SDK or toolchain: manifest/paths/icon/shims. Run before the build
# unless suppressed, so a stale Package.swift or Info.plist fails here and not
# twenty minutes into xtool.
if [ "$RUN_CHECK" = 1 ]; then
    echo "=== 0d. Consistency check (check.py) ==="
    python3 "$ROOT/tools/xtool/check.py"
fi

if [ "$PREFLIGHT_ONLY" = 1 ]; then
    echo "build.sh: preflight OK — toolchain, SDK and project are in step."
    exit 0
fi

# --- 7. The build -------------------------------------------------------------
# build-engine.sh sources env.sh (shims, SDK paths, cross-compilation vars),
# repairs the zsh scripts for bash, and runs deps -> engine -> merge -> app.
# Its own args are the first positional ones; xtool's flags follow.
echo "=== build-engine.sh ${forward[*]:-} ==="

# Without --install, exec: no post-build step, so the engine's exit status is
# the script's. With it, run in the foreground and install the ipa afterwards.
if [ "$INSTALL" = 0 ]; then
    exec bash "$ROOT/tools/xtool/build-engine.sh" "${forward[@]}"
fi

bash "$ROOT/tools/xtool/build-engine.sh" "${forward[@]}"

IPA_PATH="$ROOT/ios/xtool/Henge.ipa"
if [ ! -f "$IPA_PATH" ]; then
    echo "build.sh: build produced no $IPA_PATH" >&2
    exit 1
fi
echo "=== install: xtool install (device over USB/Wi-Fi) ==="
xtool install "$IPA_PATH"
echo "build.sh: installed. On the phone, trust the signing profile under"
echo "  Settings > General > VPN & Device Management before launching" >&1
