#!/bin/zsh
# Ensures ios/deps/ holds everything the iOS build needs. On a fresh clone this
# builds each dependency from upstream sources and the vendored Rust crate --
# no Husk checkout. See build_deps.sh for what comes from where.
#
# This is the entry point the README, package_ipa.sh and CI call. It is cheap
# when the dependencies are already staged (a file check, no rebuild).
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
DEPS="$(cd "$HERE/.." && pwd)/deps"

complete=1
for f in "$DEPS/include/slirp/libslirp.h" \
         "$DEPS/lib/libslirp.a" "$DEPS/lib/libglib-2.0.a" \
         "$DEPS/lib/libintl.a" "$DEPS/lib/libpcre2-8.a" \
         "$DEPS/lib/libffi.a" "$DEPS/lib/libhusk_rppairing.a"; do
    [ -s "$f" ] || complete=0
done
[ -s "$DEPS/StikJIT.xcframework/Info.plist" ] || complete=0
[ -s "$DEPS/StikJIT.xcframework/ios-arm64/StikJIT.framework/StikJIT" ] || complete=0
# The Linux build stages a marked placeholder because it has no xcodebuild
# (tools/xtool/build-engine.sh). On a Mac, replace it with the real framework.
if [ -f "$DEPS/StikJIT.xcframework/.henge-placeholder" ] && command -v xcodebuild >/dev/null 2>&1; then
    complete=0
fi

if ((complete)); then
    echo "iOS dependencies already present in $DEPS"
    exit 0
fi

exec "$HERE/build_deps.sh" "$@"
