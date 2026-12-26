#!/usr/bin/env bash
# The core's tests on the Linux build machine itself: builds DMKit and DMCurl, then runs their test programs side by side.
# Logs are in $INDIUM_HOME/logs/linux-<program>.txt.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
unset INDIUM_LIBRARIES # Those are Android's.
LOGS="$INDIUM_HOME/logs"
mkdir -p "$LOGS"
builds=()
for package in ${*:-DMKit DMCurl}; do
    swift build --package-path "$INDIUM_ROOT/Packages/$package" --scratch-path "$INDIUM_HOME/build/$package-linux" --build-tests \
        > "$LOGS/linux-build-$package.txt" 2>&1 & builds+=($!)
done
for build in "${builds[@]}"; do wait "$build" || { grep -hE 'error' "$LOGS"/linux-build-*.txt | sort -u | head -20; exit 1; }; done

tests=() names=()
for package in ${*:-DMKit DMCurl}; do
    products="$(swift build --package-path "$INDIUM_ROOT/Packages/$package" --scratch-path "$INDIUM_HOME/build/$package-linux" --show-bin-path)"
    for runner in "$products"/*-test-runner; do
        name="$(basename "$runner" -test-runner)"
        (cd "$products" && LD_LIBRARY_PATH="$products" "./$name-test-runner") > "$LOGS/linux-$name.txt" 2>&1 < /dev/null & tests+=($!) names+=("$name")
    done
done
failed=0
for i in "${!tests[@]}"; do
    result=ok
    wait "${tests[$i]}" || { result=FAILED; failed=1; }
    printf '%-14s %-7s %s\n' "${names[$i]}" "$result" "$(grep -E 'Executed [0-9]+ test' "$LOGS/linux-${names[$i]}.txt" | tail -1 | sed 's/^[[:space:]]*//')"
done
exit $failed
