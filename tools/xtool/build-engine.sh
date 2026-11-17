#!/usr/bin/env bash
# Build Henge's native side for iOS on Linux, then the app with xtool.
#
# Everything here is orchestration of the project's own build files:
#   1. ios/scripts/build_deps.sh       libffi/glib/libslirp + rppairing (zsh)
#   2. make ios-lib build/henge-agent.gz    engine + agent (Makefile, make 4.4)
#   3. tools/build_ios_restore.sh      restore stack (zsh)
#   4. merge the engine archives       -> ios/xtool-build/HengeEngine.xcframework
#   5. generate ios/xtool-build/linkopts.c (-ObjC replacement)
#   6. xtool dev build (from ios/)     the Swift app -> ios/xtool/Henge.app
#
# The two zsh scripts are copied CR-stripped into build/xtool/ first: the repo
# carries CRLF line endings and neither bash nor zsh accept them. The copies
# compute ROOT from $0, so running them from build/xtool/ keeps every repo
# path correct. The Makefile needs no copy: GNU make 4.4+ strips CR itself.
#
# The StikJIT xcframework is not built: ci/build-stikjit.sh needs xcodebuild.
# A placeholder satisfies build_deps.sh's completeness check (see README.md).
#
# Usage: tools/xtool/build-engine.sh           # 1-6
#        tools/xtool/build-engine.sh --native  # 1-5 only
#        tools/xtool/build-engine.sh --merge   # 4-5 only (after make ios-lib)

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

# shellcheck disable=SC1091
source "$ROOT/tools/xtool/env.sh"

WORK="$ROOT/build/xtool"
XBUILD="$ROOT/ios/xtool-build"
mkdir -p "$WORK"

# build_deps.sh checks that StikJIT.xcframework is staged, but only
# ci/build-stikjit.sh (xcodebuild) can make a real one. Linux has no
# xcodebuild, so stage a marked placeholder before its completeness check.
# The marker is what tells the macOS builds to rebuild the real framework:
# fetch_deps.sh and build_deps.sh ignore it when xcodebuild exists.
ensure_stikjit_placeholder() {
    command -v xcodebuild >/dev/null 2>&1 && return 0
    local fw="$ROOT/ios/deps/StikJIT.xcframework"
    local bin="$fw/ios-arm64/StikJIT.framework/StikJIT"
    if [ -s "$fw/Info.plist" ] && [ -s "$bin" ]; then
        return 0 # real framework or an earlier placeholder; never overwrite it
    fi
    echo "=== 0b. StikJIT placeholder (xcodebuild is unavailable) ==="
    rm -rf "$fw"
    mkdir -p "$fw/ios-arm64/StikJIT.framework"
    cat > "$fw/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>LibraryIdentifier</key>
			<string>ios-arm64</string>
			<key>LibraryPath</key>
			<string>StikJIT.framework</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>ios</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
PLIST
    cat > "$bin" <<'TXT'
StikJIT is not built on Linux: ci/build-stikjit.sh needs xcodebuild.
This placeholder is not code. The xtool build does not embed it.
TXT
    : > "$fw/.henge-placeholder"
    echo "    $fw"
}

# Both scripts compute ROOT from $0; the copies hardcode it instead, so they
# can live anywhere (the originals sit one and two levels below the root).
# build_ios_restore.sh is zsh in the repo (CRLF + one ${f:h} modifier); its
# copy is bash: CR stripped and the zsh modifier replaced with dirname.
{ echo 'ROOT="'"$ROOT"'"'; tr -d '\r' < ios/scripts/build_deps.sh | grep -v '^ROOT=' ; } > "$WORK/build_deps.sh"
{ echo 'ROOT="'"$ROOT"'"'; tr -d '\r' < tools/build_ios_restore.sh | grep -v '^ROOT=' | sed 's/"${f:h}"/"$(dirname "$f")"/g' ; } > "$WORK/build_ios_restore.sh"
chmod +x "$WORK/build_deps.sh" "$WORK/build_ios_restore.sh"

native() {
    ensure_stikjit_placeholder

    echo "=== 1. iOS dependencies (build_deps.sh) ==="
    bash "$WORK/build_deps.sh"

    echo "=== 2. Engine libraries (make ios-lib) ==="
    make ios-lib build/henge-agent.gz

    echo "=== 3. Restore stack (build_ios_restore.sh) ==="
    # libzip's cmake configure caches the compiler; a failed run leaves a
    # broken CMakeCache.txt behind (and CMAKE_SYSTEM_NAME=iOS needs the
    # compiler stated explicitly anyway — the script passes sysroot/platform
    # but no CC).
    rm -rf build/ios/deps/libzip
    bash "$WORK/build_ios_restore.sh"

    merge
}

# 4. Merge libhengevm.a + libhengerestore.a + libhengetl.a and the C
#    dependency archives into the one archive the app links (the HengeEngine
#    binary target). Duplicate member basenames are fine: the libtool shim
#    renames them, and ld only pulls the members it needs.
# 5. linkopts.c: the -framework/-l flags of project.yml and the -ObjC
#    replacement, as module-level assembler directives (see gen_carrier).
merge() {
    echo "=== 4. Merge engine archives (HengeEngine.xcframework) ==="
    mkdir -p "$XBUILD/HengeEngine.xcframework/ios-arm64"
    xcrun --sdk iphoneos libtool -static \
        -o "$XBUILD/HengeEngine.xcframework/ios-arm64/libHengeEngine.a" \
        build/ios/libhengevm.a \
        build/ios/libhengerestore.a \
        build/ios/libhengetl.a \
        build/ios/deps/libzip/lib/libzip.a \
        ios/deps/lib/libslirp.a \
        ios/deps/lib/libglib-2.0.a \
        ios/deps/lib/libintl.a \
        ios/deps/lib/libpcre2-8.a \
        ios/deps/lib/libffi.a \
        ios/deps/lib/libhusk_rppairing.a

    cat > "$XBUILD/HengeEngine.xcframework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>LibraryIdentifier</key>
			<string>ios-arm64</string>
			<key>LibraryPath</key>
			<string>libHengeEngine.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>ios</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
PLIST

    echo "=== 5. Generate the linker-option carrier (linkopts.c) ==="
    gen_carrier
}

# The carrier: the -ObjC replacement of ios/project.yml, as module-level
# assembler directives inside a C file.
#
# Why a C file and not a .S file: SwiftPM links this app with LTO
# (-object_path_lto), and the final link then receives only the merged LTO
# object — plain object files never reach the linker, so their LC_LINKER_OPTION
# load commands are silently lost (the link file list comes out empty).
# Module-level asm is part of the bitcode and survives into the linked object.
#
# The class references are the -ObjC of the xcodebuild build: strong .quad
# references (in a no_dead_strip data section, so they survive release
# dead-stripping) to every ObjC class the engine archive defines. The linker
# loads every archive member that defines one, so objc_getClass finds the
# AppKit shim's classes at run time.
#
# The other flags of project.yml need no carrier: the frameworks are
# autolinked by Swift's own imports, and the system libraries are linker
# settings of the Henge target (see ios/Package.swift).
gen_carrier() {
    local out="$XBUILD/linkopts.c"
    local archive="$XBUILD/HengeEngine.xcframework/ios-arm64/libHengeEngine.a"
    {
        echo "// Generated by tools/xtool/build-engine.sh — do not edit."
        echo "//"
        echo "// The -ObjC replacement of ios/project.yml, as module-level assembler"
        echo "// directives: strong references to every ObjC class of the engine"
        echo "// archive, so the linker loads the members that define them."
        echo "// See tools/xtool/README.md for why this is a C file."
        echo ""
        echo "__asm__("
        if [ -f "$archive" ]; then
            echo '    ".section __DATA,__henge_objc,regular,no_dead_strip\n"'
            echo '    ".p2align 3\n"'
            # -gUj: defined external symbols, Mach-O just-names output (llvm-nm).
            # llvm-nm can exit non-zero on a mixed archive, which would abort
            # the script under `set -e` before the closing ");" is written.
            llvm-nm -gUj "$archive" 2>/dev/null \
                | awk '/^_OBJC_(CLASS|CATEGORY)_\$_/ { print }' | sort -u \
                | while read -r sym; do
                    printf '    ".quad %s\\n"\n' "$sym"
                done || true
        fi
        echo ");"
    } > "$out"
    echo "    $(grep -c '\.quad ' "$out" || true) ObjC class references -> ${out#$ROOT/}"
}

# Regenerate the two symlink farms the SwiftPM targets build from:
#   ios/xtool-src/  every Swift file the xcodebuild app target compiles
#                   (ios/Henge, ios/Henge/JIT) plus the JIT helper's shared
#                   HengeJITMessages.swift
#   ios/xtool-glue/ Henge/Native/* (glue sources + headers) plus the
#                   linker-option carrier xtool-build/linkopts.c
# SwiftPM silently drops sources outside a target's path, and the farms sit
# outside ios/Henge so the xcodegen build never picks them up. Relative
# (portable through git and worktrees), recreated from scratch on every run,
# so new sources are picked up automatically.
sync() {
    echo "=== 0. Sync symlink farms (xtool-src, xtool-glue) ==="
    rm -rf "$ROOT/ios/xtool-src" "$ROOT/ios/xtool-glue"
    mkdir -p "$ROOT/ios/xtool-src" "$ROOT/ios/xtool-glue"

    # app farm: every Swift file under ios/Henge, plus the JIT helper's shared
    # messages (the xcodebuild app target compiles those too).
    ( cd "$ROOT/ios/Henge" && find . -name '*.swift' | while read -r f; do
        link="$ROOT/ios/xtool-src/$f"
        mkdir -p "$(dirname "$link")"
        ln -s "$(realpath --relative-to="$(dirname "$link")" "$ROOT/ios/Henge/$f")" "$link"
    done )
    link="$ROOT/ios/xtool-src/HengeJITMessages.swift"
    ln -s "$(realpath --relative-to="$(dirname "$link")" "$ROOT/ios/HengeJITHelper/HengeJITMessages.swift")" "$link"

    # glue farm: Henge/Native/* plus the linker-option carrier.
    for f in "$ROOT/ios/Henge/Native"/*; do
        link="$ROOT/ios/xtool-glue/$(basename "$f")"
        ln -s "$(realpath --relative-to="$(dirname "$link")" "$f")" "$link"
    done
    gen_carrier
    link="$ROOT/ios/xtool-glue/linkopts.c"
    ln -s "$(realpath --relative-to="$(dirname "$link")" "$ROOT/ios/xtool-build/linkopts.c")" "$link"

    echo "    $(find "$ROOT/ios/xtool-src" -name '*.swift' | wc -l) Swift sources, $(ls "$ROOT/ios/xtool-glue" | wc -l) glue files"
}

case "${1:-}" in
    --native) native ;;
    --merge) merge ;;
    --sync) sync ;;
    *)
        native
        sync
        echo "=== 6. App (xtool dev build, from ios/) ==="
        # env.sh's cross-compilation exports (SDKROOT, CC, CFLAGS, ...) poison
        # the manifest compilation of xtool's throwaway package; unset them.
        ( cd "$ROOT/ios" && env -u SDKROOT -u IPHONEOS_DEPLOYMENT_TARGET \
            -u CC -u CXX -u CFLAGS -u CXXFLAGS -u LDFLAGS \
            xtool dev build "$@" )
        ;;
esac
