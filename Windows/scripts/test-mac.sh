#!/bin/sh
# DMKit's tests on the Mac, each test target at the same time as the others: test-mac.sh [TARGET...]
set -eu
top=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
export TMPDIR="$scratch/tmp"
mkdir -p "$TMPDIR" "$scratch/logs"
cd "$top/Packages/DMKit"
swift build --build-tests --scratch-path "$scratch/mac-dmkit" --cache-path "$scratch/swiftpm-cache" > "$scratch/logs/mac-build.txt" 2>&1 || { grep -E 'error:' "$scratch/logs/mac-build.txt"; exit 1; }
[ $# -gt 0 ] || set -- DMCoreTests DMRuntimeTests DMMarketTests DMLinuxTests
for target; do
    (xcrun xctest "$(find "$scratch/mac-dmkit" -maxdepth 6 -name "$target.xctest" -print -quit)" > "$scratch/logs/mac-$target.txt" 2>&1 || true) &
done
wait
for target; do
    printf '%s: ' "$target"
    { grep -E 'Executed [0-9]+ tests?' "$scratch/logs/mac-$target.txt" || echo 'did not end'; } | tail -1
    grep -E "error: -\[" "$scratch/logs/mac-$target.txt" | cut -c1-300 || true
done
