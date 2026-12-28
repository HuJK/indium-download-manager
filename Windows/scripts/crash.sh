#!/usr/bin/env bash
# Runs ../test/crash.c on the machine for this processor (cpu.sh): what is written down when native code ends the program.
#   LLVM_MINGW   as in cpu.sh; for x64, too (GNU's compiler has no __try)
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
. "$top/Windows/scripts/cpu.sh"; runner
llvm="${LLVM_MINGW:-$(ls -d "$shared"/tools/llvm-mingw-*/ | tail -1)}"
source="$top/Packages/DMKit/Sources/CCrash"
mkdir -p "$scratch"
"$llvm/bin/$arch-w64-mingw32-clang" -D_WIN32_WINNT=0x0A00 -O1 -static -fms-extensions -Wall -Wno-infinite-recursion -I "$source/include" -o "$scratch/crash.exe" "$top/Windows/test/crash.c" "$source/crash_windows.c" -lpsapi
ssh "${runs_with[@]}" "$runs_on" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\tmp | Out-Null"'
scp -q "${runs_with[@]}" "$scratch/crash.exe" "$runs_on:C:/indium/tmp/crash.exe"
ssh "${runs_with[@]}" "$runs_on" 'C:\indium\tmp\crash.exe' | tr -d '\r'
