#!/usr/bin/env bash
# Builds a Swift package with its tests for Android, on the Linux build machine. XCTest comes as a shared library only,
# so Swift's own libraries are shared here too; test-android.sh puts them on the device.
# Usage: build-core.sh <package> [arm64] [more options for swift build]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
package="$1" abi="${2:-arm64}"
shift; [[ $# == 0 ]] || shift
case "$abi" in arm64) cpu=aarch64 libraries=arm64-v8a ;; *) echo "unknown: $abi" >&2; exit 1 ;; esac
# The libraries in other languages, for the packages that use them.
set -- -Xcc "-I$INDIUM_HOME/curl/$libraries/include" "${LINK[@]}" "$@"
folder="$INDIUM_ROOT/Packages/$package"
# The app's own (../Core).
[[ "$package" != IndiumAndroid ]] || folder="$INDIUM_ROOT/Android/Core"
cd "$INDIUM_ROOT"     # (Where something is called `swift`, as in INDIUM_HOME, Swift takes that for a part of itself.)
swift build --package-path "$folder" --scratch-path "$INDIUM_HOME/build/$package-$abi" \
    --swift-sdks-path "$SWIFT_SDKS" --swift-sdk "swift-$SWIFT_VERSION-RELEASE_android" \
    --triple "$cpu-unknown-linux-android${ANDROID_MIN:-29}" --build-tests "$@"
