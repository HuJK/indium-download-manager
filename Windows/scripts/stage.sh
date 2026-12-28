#!/usr/bin/env bash
# Plays a script on the program's screens on the Windows build machine, without a window, and fetches the pictures:
# stage.sh FILE [-Fresh] [-Plugins] [-Share] [-Packaged]. The steps are in Desktop/App/src/test/kotlin/org/hujk/indium/Stage.kt. Built before by check.sh Desktop and screens.sh stage.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/cpu.sh"; runner
scp -q "${runs_with[@]}" "$1" "$runs_on:C:/indium/stage.txt"
shift
"$here/on-windows.sh" --run stage.ps1 "$*"
mkdir -p "$scratch/shots"
rm -f "$scratch"/shots/stage-*.png
scp -q "${runs_with[@]}" "$runs_on:C:/indium/shots/stage-*.png" "$scratch/shots/" || true
