#!/bin/sh
# Copies the sources, builds the screens (Desktop/App) on the Windows build machine, and with "pictures" fetches pictures of them:
# screens.sh [pictures [LANGUAGE]]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
case ${INDIUM_CPU:-x64} in x64) mark= ;; *) mark=-$INDIUM_CPU ;; esac
. "$scratch/machines"
log="$scratch/logs/win-screens$mark.txt"
"$here/sync.sh" > /dev/null
code=0
set -- "${1:-app}" "${2:-}"
"$here/on-windows.sh" gradle.ps1 app "$([ "$1" = app ] || echo "$1")" $([ -z "$2" ] || echo "-Ptexts=C:/indium/src/Desktop/App/build/app/files/Languages/$2/Localizable.strings") > "$log" 2>&1 || code=$?
sed 's/\x1b\[[0-9;]*m//g' "$log" | tr -d '\r' | grep -E '^(e|w): |went wrong|BUILD|^> |Exception|^	at org.hujk' | grep -v '^> Task' | sed 's#file:///C:/indium/src/Desktop/App/src/##' | cut -c1-280 | head -50
[ "$1" != pictures ] || { mkdir -p "$scratch/pictures"; scp -q -o BatchMode=yes "$WINDOWS:C:/indium/src/Desktop/App/build/pictures/*.png" "$scratch/pictures/"; ls "$scratch/pictures"; }
exit $code
