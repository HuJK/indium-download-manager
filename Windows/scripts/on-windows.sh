#!/bin/sh
# Runs a script of this folder on the Windows build machine: on-windows.sh NAME.ps1 [ARGUMENTS]
# The machine's address is in $INDIUM_WINDOWS_SCRATCH/machines (WINDOWS=user@host), not in the repository. INDIUM_CPU=arm64: for arm64.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
. "$scratch/machines"
name=$1
shift
ssh -o BatchMode=yes "$WINDOWS" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\scripts | Out-Null"'
scp -q -o BatchMode=yes "$here"/*.ps1 "$WINDOWS:C:/indium/scripts/"
[ "${INDIUM_CPU:-x64}" = x64 ] || { set -- "$INDIUM_CPU" "$name" "$@"; name=as.ps1; }
exec ssh -o BatchMode=yes -o ServerAliveInterval=30 "$WINDOWS" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\indium\\scripts\\$name $*"
