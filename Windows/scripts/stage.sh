#!/bin/sh
# Plays a script on the program's screens on the Windows build machine, without a window, and fetches the pictures:
# stage.sh FILE [-Fresh] [-Plugins] [-Share] [-Packaged]. The steps are in Desktop/App/src/test/kotlin/org/hujk/indium/Stage.kt. Built before by check.sh Desktop and screens.sh stage.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
. "$scratch/machines"
scp -q -o BatchMode=yes "$1" "$WINDOWS:C:/indium/stage.txt"
shift
"$here/on-windows.sh" stage.ps1 "$*"
mkdir -p "$scratch/shots"
rm -f "$scratch"/shots/stage-*.png
scp -q -o BatchMode=yes "$WINDOWS:C:/indium/shots/stage-*.png" "$scratch/shots/" || true
