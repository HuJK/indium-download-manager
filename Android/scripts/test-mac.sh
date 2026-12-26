#!/usr/bin/env bash
# The core's tests on this Mac: builds DMKit and DMCurl, then runs their test bundles side by side.
# Logs are in .scratch/logs/mac-<bundle>.txt.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
LOGS="$INDIUM_SCRATCH/logs"
mkdir -p "$LOGS"

# None of an earlier version of the packages.
find -L "$INDIUM_SCRATCH/build/DMKit/debug" "$INDIUM_SCRATCH/build/DMCurl/debug" -maxdepth 1 -name '*.xctest' -exec rm -r {} + 2> /dev/null || true
builds=()
for package in DMKit DMCurl; do
    spm build "$package" --build-tests --disable-automatic-resolution > "$LOGS/mac-build-$package.txt" 2>&1 & builds+=($!)
done
for build in "${builds[@]}"; do wait "$build" || { grep -h 'error:' "$LOGS"/mac-build-*.txt; exit 1; }; done

tests=() names=()
while read -r bundle; do
    name="$(basename "$bundle" .xctest)"
    xcrun xctest "$bundle" > "$LOGS/mac-$name.txt" 2>&1 & tests+=($!) names+=("$name")
done < <(find -L "$INDIUM_SCRATCH/build/DMKit/debug" "$INDIUM_SCRATCH/build/DMCurl/debug" -maxdepth 1 -name '*.xctest')
[[ ${#tests[@]} -gt 0 ]] || { echo "no test bundles"; exit 1; }
failed=0
for i in "${!tests[@]}"; do
    result=ok
    wait "${tests[$i]}" || { result=FAILED; failed=1; }
    printf '%-14s %-7s %s\n' "${names[$i]}" "$result" "$(grep -E 'Executed [0-9]+ test' "$LOGS/mac-${names[$i]}.txt" | tail -1 | sed 's/^[[:space:]]*//')"
done
exit $failed
