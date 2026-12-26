#!/usr/bin/env bash
# On the Linux build machine: builds what is behind /dev/video0 and /dev/video1 of the plug-ins' Linux environment, libindium_media.so
# (../../Packages/DMMedia/build-platform.sh), into $INDIUM_HOME/runtime, beside libindium_linux.so (build-environment.sh).
#
# The archives (its SOURCES and LINUX_SOURCES) have to be in $INDIUM_HOME/downloads; nothing is fetched.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
MEDIA="$INDIUM_ROOT/Packages/DMMedia" work="$INDIUM_HOME/build/devices" platform=linux-x64
[[ "$(uname -m)" == x86_64 ]] || platform=linux-arm64
export CACHE="$INDIUM_HOME/downloads" WORK="$work" CC=gcc CXX=g++
for archive in $(sed -n '/^[A-Z_]*SOURCES=(/,/^)/p; /^NASM_SOURCE=/p' "$MEDIA/build-platform.sh" | awk '/https:/ {print $2}'); do
    [[ -f "$CACHE/$archive" ]] || { echo "$archive is not in $CACHE"; exit 1; }
done
bash "$MEDIA/build-platform.sh" "$platform" "$work/out"
mkdir -p "$INDIUM_HOME/runtime"; install -m 755 "$work/out/libindium_media.so" "$INDIUM_HOME/runtime/"
ls -la "$INDIUM_HOME/runtime/libindium_media.so"
