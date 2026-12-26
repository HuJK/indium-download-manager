#!/usr/bin/env bash
# The core's tests on the Mac, after a change for Linux: builds DMKit at a low priority, then runs its test bundles side by side.
# What is built and written is in $INDIUM_LINUX_SCRATCH. ProgramTests needs Packages/DMKit/Binaries/IndiumWasm.xcframework (Wasm/build.sh).
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="${INDIUM_LINUX_SCRATCH:-/Volumes/DATA/scratch/indium-linux}"
export TMPDIR="$scratch/tmp/" GOCACHE="$scratch/go-cache" GOPATH="$scratch/go-path"
mkdir -p "$TMPDIR" "$scratch/logs"
nice swift build --package-path "$repo/Packages/DMKit" --scratch-path "$scratch/build/DMKit" --cache-path "$scratch/swiftpm" \
    --disable-automatic-resolution --build-tests -j "${JOBS:-4}" > "$scratch/logs/mac-build.txt" 2>&1 || { grep 'error:' "$scratch/logs/mac-build.txt" | head -20; exit 1; }
tests=() names=()
for bundle in "$scratch"/build/DMKit/debug/*.xctest; do
    name="$(basename "$bundle" .xctest)"
    nice xcrun xctest "$bundle" > "$scratch/logs/mac-$name.txt" 2>&1 & tests+=($!) names+=("$name")
done
failed=0
for i in "${!tests[@]}"; do
    result=ok
    wait "${tests[$i]}" || { result=FAILED; failed=1; }
    printf '%-24s %-7s %s\n' "${names[$i]}" "$result" "$(grep -E 'Executed [0-9]+ test' "$scratch/logs/mac-${names[$i]}.txt" | tail -1 | sed 's/^[[:space:]]*//')"
    [[ $result == ok ]] || grep -E 'error:|Fatal error' "$scratch/logs/mac-${names[$i]}.txt" | cut -c1-300 | head -10
done
exit $failed
