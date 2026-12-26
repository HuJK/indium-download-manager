#!/usr/bin/env bash
# Builds a Swift package with its tests for Android, on the Linux build machine. XCTest comes as a shared library only,
# so Swift's own libraries are shared here too; test-android.sh puts them on the device.
# Usage: build-core.sh <package> [arm64|x86_64] [more options for swift build]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
package="$1" abi="${2:-arm64}"
shift; [[ $# == 0 ]] || shift
case "$abi" in arm64) cpu=aarch64 folder=arm64-v8a ;; x86_64) cpu=x86_64 folder=x86_64 ;; *) echo "unknown: $abi" >&2; exit 1 ;; esac
# libcurl (build-curl.sh), for the packages that use it.
[[ "$package" == DMKit ]] || set -- -Xcc "-I$INDIUM_HOME/curl/$folder/include" -Xlinker "-L$INDIUM_HOME/curl/$folder/lib" "$@"
swift build --package-path "$INDIUM_ROOT/Packages/$package" --scratch-path "$INDIUM_HOME/build/$package-$abi" \
    --swift-sdks-path "$SWIFT_SDKS" --swift-sdk "swift-$SWIFT_VERSION-RELEASE_android" \
    --triple "$cpu-unknown-linux-android${ANDROID_MIN:-29}" --build-tests "$@"
