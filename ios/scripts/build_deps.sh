#!/usr/bin/env bash
# First-build bootstrap for Henge's iOS dependencies. No Husk checkout needed.
#
# Everything the app links comes from here, into ios/deps/ (gitignored):
#   libffi, glib (+ proxy-libintl, pcre2), libslirp
#       built from pinned upstream tarballs, cross-compiled for arm64 iOS
#   StikJIT.xcframework
#       built from StikDebug/StikJIT 1.9.0 by ci/build-stikjit.sh
#   libhusk_rppairing.a
#       built from the vendored Rust crate third_party/rppairing-ios
#
# Build products and stamps live in build/ios-deps/ (also gitignored), so a
# second run is incremental. CARGO_TARGET_DIR is set there too, so cargo never
# writes into third_party/.
#
# Tools: Xcode 27+, xcodegen, meson, ninja, pkg-config, cmake, python3, curl,
# git and rustup with the aarch64-apple-ios target. On Homebrew:
#   brew install xcodegen meson ninja pkg-config cmake rustup
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IOS="$ROOT/ios"
DEPS="$IOS/deps"
WORK="$ROOT/build/ios-deps"
DL="$WORK/sources"
SRC="$WORK/src"
PREFIX="$WORK/sysroot"
STAMPS="$WORK/stamps"
PATCHES="$IOS/scripts/patches"
CRATE="$ROOT/third_party/rppairing-ios"
STIKJIT_ROOT="$WORK/StikJIT"

# Pins. These are the versions Husk used; libslirp's cross-build patch is kept
# in ios/scripts/patches/ so the build does not need Husk's tree either.
FFI_URL="https://github.com/libffi/libffi/releases/download/v3.5.0/libffi-3.5.0.tar.gz"
FFI_SHA="8c72678628a5dd8782f08ad421d5a441e42c1c5c1b33e0bc211cbfcf1f3b3978"
GLIB_URL="https://download.gnome.org/sources/glib/2.83/glib-2.83.0.tar.xz"
GLIB_SHA="a07d9e1a57a4279c5ece71c26dc44eea12bd518ea9ff695d53e722997032b614"
SLIRP_URL="https://github.com/utmapp/libslirp/releases/download/v4.9.1-release-mirror/libslirp-v4.9.1.tar.gz"
SLIRP_SHA="3970542143b7c11e6a09a4d2b50f30a133473c41f15ed0bdcc3b7a1c450d9a5c"
SLIRP_PATCH="libslirp-v4.9.1.patch"
# glib's Meson wrap normally downloads these itself. Prefetch them with curl so
# a transient urllib connection reset cannot fail the glib build.
PCRE2_URL="https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.44/pcre2-10.44.tar.bz2"
PCRE2_SHA="d34f02e113cf7193a1ebf2770d3ac527088d485d4e047ed10e5d217c6ef5de96"
PCRE2_PATCH_URL="https://wrapdb.mesonbuild.com/v2/pcre2_10.44-2/get_patch"
PCRE2_PATCH_SHA="4336d422ee9043847e5e10dbbbd01940d4c9e5027f31ccdc33a7898a1ca94009"
PROXY_LIBINTL_REV="33934de09af6a6627eb44e310a8079df009abdbb"
PROXY_LIBINTL_URL="https://github.com/frida/proxy-libintl.git"

ARCH=arm64
SDK=iphoneos
SDKMINVER=17.0
TARGET=aarch64-apple-ios
NCPU="$(sysctl -n hw.ncpu)"

export PATH="$HOME/.cargo/bin:$PATH"

need_tools() {
    local missing=() t
    for t in curl tar xcrun xcodegen meson ninja pkg-config cmake python3 git patch shasum cargo rustc; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done
    if ((${#missing[@]})); then
        echo "Missing build tools: ${missing[*]}" >&2
        echo "Install with: brew install xcodegen meson ninja pkg-config cmake rust" >&2
        exit 1
    fi
    # rustup manages targets; a standalone Rust distribution (Homebrew's rust,
    # for instance) may already ship the iOS standard library, which is fine.
    if command -v rustup >/dev/null 2>&1; then
        if ! rustup target list --installed | grep -qx "$TARGET"; then
            echo "[rust ] adding target $TARGET"
            rustup target add "$TARGET"
        fi
    elif [ ! -d "$(rustc --print sysroot)/lib/rustlib/$TARGET" ]; then
        echo "Rust target $TARGET is missing. Install rustup and run: rustup target add $TARGET" >&2
        exit 1
    fi
}

fetch_file() { # url sha256 destination
    local url="$1" sha="$2" dest="$3" got
    mkdir -p "$(dirname "$dest")"
    if [ ! -s "$dest" ]; then
        echo "[fetch] $(basename "$dest")"
        curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
            -o "$dest.part" "$url"
        mv "$dest.part" "$dest"
    fi
    got="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [ "$got" != "$sha" ]; then
        echo "SHA256 mismatch for $dest: expected $sha, got $got" >&2
        echo "Delete $dest and rerun to fetch it again." >&2
        exit 1
    fi
}

fetch_unpack() { # url sha256
    local url="$1" sha="$2" name stamp
    name="$(basename "$url")"
    mkdir -p "$DL" "$SRC" "$STAMPS"
    fetch_file "$url" "$sha" "$DL/$name"
    stamp="$STAMPS/unpack-$name"
    if [ ! -f "$stamp" ]; then
        echo "[unpack] $name"
        tar -xf "$DL/$name" -C "$SRC"
        touch "$stamp"
    fi
}

fetch_git_commit() { # url revision directory
    local url="$1" rev="$2" dir="$3" attempt current
    current="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
    if [ "$current" = "$rev" ]; then
        return
    fi
    for attempt in 1 2 3; do
        echo "[fetch] $(basename "$dir") $rev (attempt $attempt)"
        rm -rf "$dir"
        mkdir -p "$dir"
        git -C "$dir" init -q
        git -C "$dir" remote add origin "$url"
        if git -C "$dir" fetch --depth 1 origin "$rev" \
            && git -C "$dir" checkout --detach "$rev"; then
            current="$(git -C "$dir" rev-parse HEAD)"
            [ "$current" = "$rev" ] && return
        fi
        sleep $((attempt * 2))
    done
    echo "Could not fetch $url at $rev" >&2
    exit 1
}

stage() { [ -f "$STAMPS/$1" ]; } # has a stage finished?
mark()  { touch "$STAMPS/$1"; }

meson_quote() { echo "'$(echo $* | sed "s/ /','/g")'"; }

gen_cross() { # file system
    local cross="$1" system="$2"
    cat > "$cross" <<EOF
[properties]
needs_exe_wrapper = true
[built-in options]
c_args = [$(meson_quote $CFLAGS)]
cpp_args = [$(meson_quote $CXXFLAGS)]
objc_args = [$(meson_quote $OBJCFLAGS)]
objcpp_args = [$(meson_quote $OBJCFLAGS)]
c_link_args = [$(meson_quote $LDFLAGS)]
cpp_link_args = [$(meson_quote $LDFLAGS)]
objc_link_args = [$(meson_quote $LDFLAGS)]
objcpp_link_args = [$(meson_quote $LDFLAGS)]
[binaries]
c = [$(meson_quote $CC)]
cpp = [$(meson_quote $CXX)]
objc = [$(meson_quote $OBJCC)]
objcpp = [$(meson_quote $OBJCC)]
ar = ['$AR']
nm = ['$NM']
ranlib = ['$RANLIB']
strip = ['$STRIP', '-x']
pkg-config = ['$PKG_CONFIG']
pkgconfig = ['$PKG_CONFIG']
python = ['$(command -v python3)']
[host_machine]
system = '$system'
EOF
    if [ "$system" = "darwin" ]; then
        echo "kernel = 'xnu'" >> "$cross"
        echo "subsystem = 'ios'" >> "$cross"
    fi
    cat >> "$cross" <<EOF
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF
}

fail_log() { # stage log
    echo "[FAIL] $1 -- last lines of $2:" >&2
    tail -30 "$2" >&2 || true
    exit 1
}

need_tools
mkdir -p "$DL" "$SRC" "$PREFIX" "$STAMPS" "$DEPS/lib" "$DEPS/include"

SDKROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"
CFLAGS_TARGET="-target $ARCH-apple-ios$SDKMINVER"
export CC="$(xcrun --sdk "$SDK" --find clang) $CFLAGS_TARGET"
export CXX="$(xcrun --sdk "$SDK" --find clang++) $CFLAGS_TARGET"
export OBJCC="$(xcrun --sdk "$SDK" --find clang)"
export AR="$(xcrun --sdk "$SDK" --find ar)"
export NM="$(xcrun --sdk "$SDK" --find nm)"
export RANLIB="$(xcrun --sdk "$SDK" --find ranlib)"
export STRIP="$(xcrun --sdk "$SDK" --find strip)"
export CFLAGS="-arch $ARCH -isysroot $SDKROOT -I$PREFIX/include $CFLAGS_TARGET -O2"
export CXXFLAGS="$CFLAGS"
export CPPFLAGS="-arch $ARCH -isysroot $SDKROOT -I$PREFIX/include $CFLAGS_TARGET"
export OBJCFLAGS="$CFLAGS"
export LDFLAGS="-arch $ARCH -isysroot $SDKROOT -L$PREFIX/lib $CFLAGS_TARGET"
# Host Homebrew libraries must never leak into an iOS link.
export PKG_CONFIG="$(command -v pkg-config)"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig"
unset PKG_CONFIG_PATH

echo "=== Henge iOS dependencies ==="
echo "    SDK   $SDKROOT"
echo "    work  $WORK"
echo "    deps  $DEPS"

fetch_unpack "$FFI_URL" "$FFI_SHA"
fetch_unpack "$GLIB_URL" "$GLIB_SHA"
fetch_unpack "$SLIRP_URL" "$SLIRP_SHA"

# Meson looks for these exact names in glib's subproject cache. Supplying the
# checksummed files ourselves avoids Meson's less resilient urllib downloader.
GLIB_SRC="$SRC/glib-2.83.0"
PCRE_CACHE="$GLIB_SRC/subprojects/packagecache"
fetch_file "$PCRE2_URL" "$PCRE2_SHA" "$PCRE_CACHE/pcre2-10.44.tar.bz2"
fetch_file "$PCRE2_PATCH_URL" "$PCRE2_PATCH_SHA" "$PCRE_CACHE/pcre2_10.44-2_patch.zip"

# GLib normally clones proxy-libintl through a Git wrap. Prefetch the pinned
# commit with retries so a transient clone failure cannot fail the build.
fetch_git_commit "$PROXY_LIBINTL_URL" "$PROXY_LIBINTL_REV" \
    "$GLIB_SRC/subprojects/proxy-libintl"

CROSS_IOS="$WORK/cross-ios.meson"
CROSS_DARWIN="$WORK/cross-darwin.meson"
gen_cross "$CROSS_IOS" ios
gen_cross "$CROSS_DARWIN" darwin

# 1. libffi (autotools)
if ! stage libffi; then
    echo "[build] libffi-3.5.0"
    ( cd "$SRC/libffi-3.5.0" \
      && ./configure --host=aarch64-apple-darwin --prefix="$PREFIX" \
                     --enable-static --disable-shared \
      && make -j"$NCPU" \
      && make install ) > "$WORK/libffi.log" 2>&1 || fail_log libffi "$WORK/libffi.log"
    mark libffi
fi

# 2. glib (brings proxy-libintl and pcre2 as meson subprojects)
if ! stage glib; then
    echo "[build] glib-2.83.0"
    rm -rf "$SRC/glib-2.83.0/_henge_build"
    ( cd "$SRC/glib-2.83.0" \
      && meson setup _henge_build --cross-file "$CROSS_IOS" --prefix="$PREFIX" \
             --buildtype=release --default-library=static \
             -Dtests=false -Dnls=disabled -Dintrospection=disabled \
             -Dselinux=disabled -Dlibmount=disabled -Ddtrace=disabled \
             -Dman-pages=disabled -Dglib_debug=disabled -Dxattr=false \
      && meson compile -C _henge_build -j "$NCPU" \
      && meson install -C _henge_build ) > "$WORK/glib.log" 2>&1 || fail_log glib "$WORK/glib.log"
    mark glib
fi

# 3. libslirp (its meson.build needs the vendored iOS patch)
if ! stage libslirp; then
    echo "[build] libslirp-v4.9.1"
    if [ ! -f "$SRC/libslirp-v4.9.1/.henge-patched" ]; then
        ( cd "$SRC/libslirp-v4.9.1" && patch -p1 -N -r - < "$PATCHES/$SLIRP_PATCH" ) \
            > "$WORK/libslirp-patch.log" 2>&1 || fail_log libslirp-patch "$WORK/libslirp-patch.log"
        touch "$SRC/libslirp-v4.9.1/.henge-patched"
    fi
    rm -rf "$SRC/libslirp-v4.9.1/_henge_build"
    ( cd "$SRC/libslirp-v4.9.1" \
      && meson setup _henge_build --cross-file "$CROSS_DARWIN" --prefix="$PREFIX" \
             --buildtype=release --default-library=static \
      && meson compile -C _henge_build -j "$NCPU" \
      && meson install -C _henge_build ) > "$WORK/libslirp.log" 2>&1 || fail_log libslirp "$WORK/libslirp.log"
    mark libslirp
fi

# Stage the headers (Makefile's -I$(IOS_DEPS)/include/slirp) and archives
# (Xcode's LIBRARY_SEARCH_PATHS = $(SRCROOT)/deps/lib).
rm -rf "$DEPS/include/slirp"
cp -R "$PREFIX/include/slirp" "$DEPS/include/slirp"
for l in libslirp.a libglib-2.0.a libintl.a libpcre2-8.a libffi.a; do
    if [ -f "$PREFIX/lib/$l" ]; then cp "$PREFIX/lib/$l" "$DEPS/lib/$l"; fi
done

# 4. StikJIT.xcframework, from its own upstream (the high-address patch lives
#    in ci/, the pinned revision in ci/build-stikjit.sh).
#    A Linux placeholder (tools/xtool/build-engine.sh) is marked; when
#    xcodebuild exists, drop it and build the real framework.
if [ -f "$DEPS/StikJIT.xcframework/.henge-placeholder" ] && command -v xcodebuild >/dev/null 2>&1; then
    rm -rf "$DEPS/StikJIT.xcframework"
fi
if [ ! -d "$DEPS/StikJIT.xcframework" ]; then
    echo "[build] StikJIT.xcframework (StikDebug/StikJIT 1.9.0)"
    rm -rf "$STIKJIT_ROOT"
    # Xcode interprets CC as an executable path, so the cross compiler value
    # above ("clang -target ...") is not a usable executable for xcodebuild.
    # Build StikJIT with Xcode's own compiler settings instead.
    (
        unset CC CXX OBJC CFLAGS CXXFLAGS CPPFLAGS OBJCFLAGS LDFLAGS
        unset AR NM RANLIB STRIP PKG_CONFIG PKG_CONFIG_LIBDIR
        bash "$ROOT/ci/build-stikjit.sh" "$STIKJIT_ROOT"
    )
    rm -rf "$DEPS/StikJIT.xcframework"
    ditto "$STIKJIT_ROOT/StikJIT.xcframework" "$DEPS/StikJIT.xcframework"
fi

# 5. On-device pairing (iOS 27+), from the vendored Rust crate.
if [ ! -s "$DEPS/lib/libhusk_rppairing.a" ]; then
    echo "[build] libhusk_rppairing.a (third_party/rppairing-ios)"
    export CARGO_TARGET_DIR="$WORK/cargo"
    export IPHONEOS_DEPLOYMENT_TARGET="$SDKMINVER"
    ( cd "$CRATE" && cargo build --release --locked --target "$TARGET" ) \
        > "$WORK/rppairing.log" 2>&1 || fail_log rppairing "$WORK/rppairing.log"
    cp "$CARGO_TARGET_DIR/$TARGET/release/libhusk_rppairing.a" "$DEPS/lib/"
fi

# Everything the Makefile and the Xcode project expect.
required=(
    "$DEPS/include/slirp/libslirp.h"
    "$DEPS/lib/libslirp.a"
    "$DEPS/lib/libglib-2.0.a"
    "$DEPS/lib/libintl.a"
    "$DEPS/lib/libpcre2-8.a"
    "$DEPS/lib/libffi.a"
    "$DEPS/lib/libhusk_rppairing.a"
    "$DEPS/StikJIT.xcframework/Info.plist"
    "$DEPS/StikJIT.xcframework/ios-arm64/StikJIT.framework/StikJIT"
)
for f in "${required[@]}"; do
    if [ ! -s "$f" ]; then
        echo "Missing iOS dependency: $f" >&2
        exit 1
    fi
done

echo "=== ready: $DEPS ==="
ls -1 "$DEPS/lib"
