#!/usr/bin/env bash
# Runs a package's tests as check.sh built them, on the Windows build machine; those for arm64 on one of that kind (to-arm64.sh): test.sh [PACKAGE] [TARGET[.CLASS[/test]]...]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
case ${INDIUM_CPU:-x64} in x64) mark= ;; *) mark=-$INDIUM_CPU ;; esac
package=${1:-DMKit}
[ $# -eq 0 ] || shift
if [ $# -eq 0 ]; then
    cd "$here/../../Packages/$package/Tests"
    # Every class with tests; those that take longest first.
    set -- $(grep -roE '^(@MainActor )?(final )?class [A-Za-z0-9]+: XCTestCase' --include='*.swift' . | sed -E 's#^\./([^/]+)/.*class ([A-Za-z0-9]+):.*#\1.\2#' |
        sort -u | awk '/HTTPDownloadEngine|Stream|EngineContract|DaemonEngine|Gopeed/ {print "0 " $0; next} {print "1 " $0}' | sort -k1,1 -s | cut -d' ' -f2)
fi
code=0
"$here/on-windows.sh" --run test.ps1 "$package" "$*" > "$scratch/logs/win-test-$package$mark.txt" 2>&1 || code=$?
cut -c1-330 "$scratch/logs/win-test-$package$mark.txt"
exit $code
