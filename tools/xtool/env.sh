#!/bin/bash
# Environment for building Henge for iOS on Linux with xtool.
#
#   source tools/xtool/env.sh
#
# Puts the shims (tools/xtool/shims) ahead of everything on PATH and exports
# the cross-compilation variables that cmake and cc-rs pick up from the
# environment. Mirrors the approach proven in GoldenNugget-mobile.
#
# Idempotent: running it twice does not stack the PATH entries.

HXROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export HENGE_XTOOL_ROOT="$HXROOT"

SWIFT_BIN="${XTOOL_SHIM_SWIFT_BIN:-$HOME/.local/share/swiftly/bin}"
VENV="$HXROOT/build/tools/venv"

if [ -n "${HENGE_XTOOL_ENV_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
export HENGE_XTOOL_ENV_LOADED=1

# 1. Shims first, then the Swift toolchain's clang/llvm-binutils/ld64.lld.
case ":$PATH:" in
    *":$HXROOT/tools/xtool/shims:"*) ;;
    *) export PATH="$HXROOT/tools/xtool/shims:$SWIFT_BIN:$PATH" ;;
esac
chmod +x "$HXROOT"/tools/xtool/shims/* 2>/dev/null || true

# 2. SDK locations (resolve the iPhoneOS.sdk symlink so logs name a version).
XTOOL_SDK_BUNDLE="${XTOOL_SDK_BUNDLE:-$HOME/.swiftpm/swift-sdks/darwin.artifactbundle}"
export XTOOL_SDK_BUNDLE
IOS_SDK="$XTOOL_SDK_BUNDLE/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
MACOS_SDK="$XTOOL_SDK_BUNDLE/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
IOS_SDK="$(readlink -f "$IOS_SDK")"
MACOS_SDK="$(readlink -f "$MACOS_SDK")"
export IOS_SDK MACOS_SDK
[ -d "$IOS_SDK" ] || { echo "env.sh: no iPhoneOS.sdk under $XTOOL_SDK_BUNDLE — run: xtool sdk install" >&2; return 1 2>/dev/null || exit 1; }

# 3. Cross-compilation variables for cmake (libzip in tools/build_ios_restore.sh).
#    cc-rs (Rust) reads the per-target variants below; see build-airlift-ffi-ios.sh
#    in GoldenNugget-mobile for the origin of this pattern.
export SDKROOT="$IOS_SDK"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CC_aarch64_apple_ios="$SWIFT_BIN/clang"
export CFLAGS_aarch64_apple_ios="--target=arm64-apple-ios17.0 -isysroot $IOS_SDK"
export AR_aarch64_apple_ios="$SWIFT_BIN/llvm-ar"

# cmake also initializes flags from these plain variables. The compiler is the
# clang-darwin wrapper (carries --ld-path and the -platform_version/-arch the
# toolset linker demands) so libzip's compiler checks link. CMAKE_SYSTEM_NAME=iOS
# makes cmake reject host compilers, so the toolchain file states everything.
cat > "$HXROOT/build/tools/ios-toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_C_COMPILER $HXROOT/tools/xtool/shims/clang-darwin)
set(CMAKE_CXX_COMPILER $HXROOT/tools/xtool/shims/clang++-darwin)
set(CMAKE_OSX_ARCHITECTURES arm64)
set(CMAKE_OSX_DEPLOYMENT_TARGET 17.0)
set(CMAKE_OSX_SYSROOT $IOS_SDK)
EOF
export CMAKE_TOOLCHAIN_FILE="$HXROOT/build/tools/ios-toolchain.cmake"

# 4. Meson (glib / libslirp cross builds) from the local venv.
#    (The scripts are run with bash by build-engine.sh — the repo copies are
#    zsh-flavored, but bash-compatible; the local zsh build proved unreliable.)
if [ -x "$VENV/bin/meson" ]; then
    case ":$PATH:" in
        *":$VENV/bin:"*) ;;
        *) export PATH="$VENV/bin:$PATH" ;;
    esac
fi

echo "env.sh: iOS SDK $IOS_SDK"
echo "env.sh: clang  $SWIFT_BIN/clang"
