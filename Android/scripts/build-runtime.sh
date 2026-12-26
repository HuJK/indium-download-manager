#!/usr/bin/env bash
# Builds the Linux environment for Android on the Linux build machine: libindium_linux.so (../../Linux/build.sh) and
# libindium_media.so, what is behind its /dev/video* (../../Packages/DMMedia/build-platform.sh), into $INDIUM_HOME/runtime/arm64-v8a/lib.
#
# The fork's sources have to be in $INDIUM_HOME/ish-arm64 (ISH_SRC), SQLite's amalgamation in downloads/sqlite, and the archives in
# downloads/media: what is missing there build-platform.sh fetches.
# Usage: build-runtime.sh
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
WORK="$INDIUM_HOME/build/runtime" OUT="$INDIUM_HOME/runtime/arm64-v8a/lib"
export ISH_SRC="${ISH_SRC:-$INDIUM_HOME/ish-arm64}" SQLITE_SRC="$INDIUM_HOME/downloads/sqlite"
for needed in "$ISH_SRC/meson.build" "$SQLITE_SRC/sqlite3.c"; do [[ -f "$needed" ]] || { echo "error: $needed is not there" >&2; exit 1; }; done
mkdir -p "$WORK" "$OUT"
WORK="$WORK/linux" bash "$INDIUM_ROOT/Linux/build.sh" android-arm64 "$WORK/out"
CACHE="$INDIUM_HOME/downloads/media" WORK="$WORK/media" bash "$INDIUM_ROOT/Packages/DMMedia/build-platform.sh" android-arm64 "$WORK/out"
for library in libindium_linux libindium_media; do
    "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-unneeded -o "$OUT/$library.so" "$WORK/out/$library.so"
    printf '%s.so: %s KB\n' "$library" "$(($(stat -c %s "$OUT/$library.so") / 1024))"
done
