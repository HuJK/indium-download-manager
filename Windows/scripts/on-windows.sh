#!/usr/bin/env bash
# Runs a script of this folder on the Windows build machine: on-windows.sh [--run] NAME.ps1 [ARGUMENTS]
# The machine's address is in $INDIUM_WINDOWS_SCRATCH/machines (WINDOWS=user@host), not in the repository. INDIUM_CPU=arm64: for arm64.
# --run: what it does runs programs that were built, which for arm64 another machine does (cpu.sh, WINDOWS_ARM64).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/cpu.sh"
runner
if [ "$1" = --run ]; then shift; else runs_with=(-o BatchMode=yes); runs_on="$WINDOWS"; fi
name=$1
shift
ssh "${runs_with[@]}" "$runs_on" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\scripts | Out-Null"'
scp -q "${runs_with[@]}" "$here"/*.ps1 "$runs_on:C:/indium/scripts/"
[ "$cpu" = x64 ] || { set -- "$cpu" "$name" "$@"; name=as.ps1; }
exec ssh "${runs_with[@]}" -o ServerAliveInterval=30 "$runs_on" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\indium\\scripts\\$name $*"
