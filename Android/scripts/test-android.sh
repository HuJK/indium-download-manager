#!/usr/bin/env bash
# Fetches the test programs build-core.sh made on the Linux machine and runs them side by side in the emulator on this Mac.
# Usage: LINUX=user@host test-android.sh <package> [test program, such as DMCoreTests] [options for it]
# LINUX can also be in .scratch/machines. Logs are in .scratch/logs/android-<program>.txt.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
[[ ! -f "$INDIUM_SCRATCH/machines" ]] || . "$INDIUM_SCRATCH/machines"
package="$1" only="${2:-}"
shift; [[ $# == 0 ]] || shift
REMOTE="${LINUX_HOME:-/root/indium}" SERIAL="${ANDROID_SERIAL:-emulator-5580}" LOGS="$INDIUM_SCRATCH/logs"
HERE="$INDIUM_SCRATCH/device/$package" THERE="/data/local/tmp/indium/$package"
device() { adb -s "$SERIAL" "$@"; }

mkdir -p "$HERE" "$LOGS"
rsync -a --delete --include '*-test-runner' --include crash-probe --include '*.so' --include '*.bundle/***' --include '*.resources/***' --exclude '*' \
    "$LINUX:$REMOTE/build/$package-arm64/out/Products/Debug-android-aarch64/" "$HERE/program/"
rsync -a --include '*.so' --exclude '*' \
    "$LINUX:$REMOTE/swift-sdks/*.artifactbundle/swift-android/swift-resources/usr/lib/swift-aarch64/android/" "$HERE/libraries/"
rsync -a "$LINUX:$REMOTE/android-sdk/ndk/*/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" "$HERE/libraries/"
rsync -a "$LINUX:$REMOTE/curl/arm64-v8a/lib/libindiumcurl.so" "$LINUX:$REMOTE/media/arm64-v8a/lib/*.so" "$LINUX:$REMOTE/runtime/arm64-v8a/lib/*.so" "$LINUX:$REMOTE/torrent/arm64-v8a/lib/*.so" "$LINUX:$REMOTE/rust-libraries/arm64-v8a/lib/*.so" "$HERE/libraries/"

device shell mkdir -p "$THERE/tmp"
device push --sync "$HERE/program" "$HERE/libraries" "$THERE/" > /dev/null 2>&1
# What tests read of the repository (sourceFile in DMTestSupport).
SOURCES=/data/local/tmp/indium/src
device shell mkdir -p "$SOURCES/Wasm" "$SOURCES/Packages/DMKit" "$SOURCES/Packages/DMMedia"
device push --sync "$INDIUM_ROOT/App" "$INDIUM_ROOT/Samples" "$INDIUM_ROOT/Translations" "$SOURCES/" > /dev/null 2>&1
device push --sync "$INDIUM_ROOT/Wasm/wit" "$SOURCES/Wasm/" > /dev/null 2>&1
device push --sync "$INDIUM_ROOT/Packages/DMKit/Tests" "$SOURCES/Packages/DMKit/" > /dev/null 2>&1
device push --sync "$INDIUM_ROOT/Packages/DMMedia/Tests" "$SOURCES/Packages/DMMedia/" > /dev/null 2>&1
# Go and tar, if they are there (test-tools.sh).
TOOLS=/data/local/tmp/indium/tools/bin

tests=() names=()
for runner in "$HERE"/program/${only:-*}-test-runner; do
    name="$(basename "$runner" -test-runner)"
    device shell "cd $THERE/program && chmod 755 $name-test-runner && { [ ! -f crash-probe ] || chmod 755 crash-probe; } && LD_LIBRARY_PATH=$THERE/program:$THERE/libraries TMPDIR=$THERE/tmp HOME=$THERE/tmp INDIUM_SOURCES=$SOURCES ${INDIUM_ONLINE:+INDIUM_ONLINE=1} ${INDIUM_TRANSLATE:+INDIUM_TRANSLATE=1} PATH=$TOOLS:\$PATH timeout ${TEST_SECONDS:-300} ./$name-test-runner $*" \
        > "$LOGS/android-$name.txt" 2>&1 < /dev/null & tests+=($!) names+=("$name")
done
failed=0
for i in "${!tests[@]}"; do
    result=ok
    wait "${tests[$i]}" || { result=FAILED; failed=1; }
    printf '%-14s %-7s %s\n' "${names[$i]}" "$result" "$(grep -E 'Executed [0-9]+ test' "$LOGS/android-${names[$i]}.txt" | tail -1 | sed 's/^[[:space:]]*//')"
done
exit $failed
