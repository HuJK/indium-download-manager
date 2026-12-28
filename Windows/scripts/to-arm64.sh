#!/usr/bin/env bash
# Takes to an arm64 machine (cpu.sh, WINDOWS_ARM64) what the x64 one built for it, and the sources, which the tests read:
#   INDIUM_CPU=arm64 to-arm64.sh [PACKAGE...]    as for check.sh, which has to have run; then test.sh and stage.sh with INDIUM_CPU=arm64
# The machine needs nothing but SSH. All goes to C:\indium there.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export INDIUM_CPU=arm64
. "$here/cpu.sh"; runner
"$here/on-windows.sh" pack-arm64.ps1 "$*"
mkdir -p "$scratch"
scp -q -o BatchMode=yes "$WINDOWS:C:/indium/tmp/arm64.tar" "$scratch/arm64.tar"
ssh "${runs_with[@]}" "$runs_on" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\scripts, C:\indium\src, C:\indium\tmp | Out-Null"'
# The sources as sync.sh sends them, all of them each time.
(cd "$here/../.." && COPYFILE_DISABLE=1 tar --no-xattrs -cf "$scratch/src.tar" -T <(grep -v '/Binaries/windows-x64/' "$shared/files.txt"))
scp -q "${runs_with[@]}" "$scratch/src.tar" "$shared/files.txt" "$runs_on:C:/indium/"
"$here/on-windows.sh" --run unpack.ps1
scp -q "${runs_with[@]}" "$scratch/arm64.tar" "$runs_on:C:/indium/tmp/arm64.tar"
ssh "${runs_with[@]}" "$runs_on" 'tar.exe -xf C:\indium\tmp\arm64.tar -C C:\indium; Remove-Item C:\indium\tmp\arm64.tar'
