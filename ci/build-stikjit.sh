#!/usr/bin/env bash
# Rebuild StikJIT 1.9.0 with full-width debugserver addresses. Its shipped
# nine-digit packet format truncates JIT mappings above 0xfffffffff on iPads.
set -euo pipefail

HENGE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STIKJIT_ROOT="${1:?StikJIT checkout path required}"
STIKJIT_REV=32287268fa5824f9edce4cb359f5833ce0cf7b00

clone_stikjit() {
    local attempt
    for attempt in 1 2 3; do
        rm -rf "$STIKJIT_ROOT"
        if git clone --depth 1 --branch 1.9.0 https://github.com/StikDebug/StikJIT.git "$STIKJIT_ROOT"; then
            return
        fi
        echo "StikJIT clone attempt $attempt failed; retrying" >&2
        sleep $((attempt * 2))
    done
    return 1
}

clone_stikjit
test "$(git -C "$STIKJIT_ROOT" rev-parse HEAD)" = "$STIKJIT_REV"
git -C "$STIKJIT_ROOT" apply "$HENGE_ROOT/ci/stikjit-high-address.patch"

cd "$STIKJIT_ROOT"
xcodegen generate
xcodebuild archive -project StikJIT.xcodeproj -scheme StikJIT -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -archivePath build/StikJIT \
    BUILD_LIBRARY_FOR_DISTRIBUTION=YES CODE_SIGNING_ALLOWED=NO -quiet
xcodebuild -create-xcframework \
    -framework build/StikJIT.xcarchive/Products/Library/Frameworks/StikJIT.framework \
    -output StikJIT.xcframework

# StikJIT declares a public enum named `StikJIT`, shadowing its own module name.
# Library evolution makes the compiler write module-qualified references such as
# `StikJIT.DDIPaths` into the swiftinterface. Xcode 27's Swift 6.4 resolves those
# while building the client, but Swift 6.3 (Xcode 26.x) binds `StikJIT` to the
# enum and fails with "not a member type". The interface is the module's own
# source, so dropping the module prefix leaves every reference resolvable in the
# scope it was written in.
find StikJIT.xcframework -path '*/Modules/StikJIT.swiftmodule/*.swiftinterface' \
    -exec perl -pi -e 's/StikJIT\.//g' {} +
