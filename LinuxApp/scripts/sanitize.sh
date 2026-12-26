#!/usr/bin/env bash
# On the Linux build machine: a package's tests with the thread sanitizer, eight times, four at once: sanitize.sh DMSockets
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
# (Without the Linux environment.)
export INDIUM_LIBRARIES="$INDIUM_HOME/media/lib"
package="${1:-DMSockets}"; log="$INDIUM_HOME/logs/tsan-$package"
place="--package-path $INDIUM_ROOT/Packages/$package --scratch-path $INDIUM_HOME/build/$package-tsan --force-resolved-versions --sanitize=thread $INDIUM_FLAGS"
swift build $place --build-tests > "$log-build.txt" 2>&1 || { grep 'error:' "$log-build.txt" | head; exit 1; }
products="$(swift build $place --show-bin-path)"
export products log package
one() { cd "$products"; r=0; LD_LIBRARY_PATH="$products:$INDIUM_LIBRARIES" TSAN_OPTIONS="halt_on_error=0 exitcode=66" timeout 100 "./${package}Tests-test-runner" > "$log-$1.txt" 2>&1 || r=$?; echo "run $1: exit $r, $(grep -E 'Executed' "$log-$1.txt" | tail -1 | xargs), $(grep -c 'WARNING: ThreadSanitizer' "$log-$1.txt" || true) races"; }
export -f one
seq 8 | xargs -P 4 -I{} bash -c 'one {}'
grep -h -A12 "WARNING: ThreadSanitizer" "$log"-[1-8].txt | grep -E "WARNING|#[0-4] " | grep -E "WARNING|DMSockets|DMSniff|CTLS" | sort | uniq -c | sort -rn | head -20
