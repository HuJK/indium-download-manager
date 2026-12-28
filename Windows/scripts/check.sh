#!/bin/sh
# Copies the sources, builds packages on the Windows build machine, side by side, and shows what is wrong: check.sh [PACKAGE...]
# "Desktop" is the program (Desktop/Core). All that was said is in $INDIUM_WINDOWS_SCRATCH/logs/win-<package>.txt.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
case ${INDIUM_CPU:-x64} in x64) mark= ;; *) mark=-$INDIUM_CPU ;; esac
[ $# -gt 0 ] || set -- DMKit
mkdir -p "$scratch/logs"
"$here/sync.sh" > /dev/null
for package in "$@"; do "$here/on-windows.sh" build.ps1 "$package" > "$scratch/logs/win-$package$mark.txt" 2>&1 & done
wait
for package in "$@"; do
    log="$scratch/logs/win-$package$mark.txt"
    echo "== $package: $(grep -E 'Build complete' "$log" || echo failed)"
    sed 's/\x1b\[[0-9;]*m//g' "$log" | tr -d '\r' | grep -E '^[^ ].*error:|error LNK|undefined symbol' | grep -v 'failed with a nonzero' | sed 's/^C:\\indium\\src\\//' | sort -u | cut -c1-260 | head -60 || true
done
