#!/usr/bin/env bash
# Builds the plug-ins' Linux environment for Windows on the Mac, with mingw-w64 (cpu.sh): indium_linux.dll and .lib, in
# Packages/DMKit/Binaries/windows-<cpu> (../../Linux/build.sh; the kernel is the fork's). For x64 its processor is dynarmic's, built here, too.
#   build-curl.sh and build-torrent.sh have to have run (zlib's and Boost's sources)
#
#   ISH_SRC      the fork's checkout (default: ish-arm64 beside this one). Its deps/build-dynarmic.sh fetches dynarmic from GitHub, unless
#                it is in deps/dynarmic already
#   SQLITE_SRC   a folder with SQLite's amalgamation, sqlite3.c and sqlite3.h, of the version below (sqlite.org)
#   MESON        meson to use (default: from PATH)
set -euo pipefail
sqlite=3.50.6 sqlite_c=0cb9a315f15fcb9d86722879942a81b2f4e912175612dbd5181e0a9a4f7698ef sqlite_h=9029c92d5b0bd7511a9f0674b88475802732b8c0b13e3e299bedb320fe40b35c
top="$(cd "$(dirname "$0")/../.." && pwd)"
. "$(dirname "$0")/cpu.sh"
work="$scratch/linux"
out="$top/Packages/DMKit/Binaries/$platform"; llvm="$(brew --prefix llvm)/bin"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
export ISH_SRC="${ISH_SRC:-$top/../ish-arm64}" SQLITE_SRC="${SQLITE_SRC:?a folder with the amalgamation of SQLite $sqlite}" ZLIB_SRC="${ZLIB_SRC:-$shared/curl-src/zlib}"
[ -f "$ISH_SRC/deps/build-dynarmic.sh" ] || die "the kernel's fork is not in $ISH_SRC"
# (The fork's script patches it only when it fetches it.)
[ ! -d "$ISH_SRC/deps/dynarmic" ] || git -C "$ISH_SRC/deps/dynarmic" apply --check -R ../dynarmic-indium.patch 2> /dev/null || die "$ISH_SRC/deps/dynarmic has not the fork's patch of today: put it away, it is fetched again"
for file in c h; do want="sqlite_$file"; [ "$(shasum -a 256 "$SQLITE_SRC/sqlite3.$file" | cut -d' ' -f1)" = "${!want}" ] || die "$SQLITE_SRC/sqlite3.$file is not SQLite $sqlite's"; done
[ -f "$ZLIB_SRC/zlib.h" ] || die "zlib's sources are not in $ZLIB_SRC (build-curl.sh)"
mkdir -p "$work" "$out"

# On arm64 the kernel translates by itself.
if [ "$cpu" = x64 ]; then
    boost="$scratch/torrent/src/boost-$(sed -n 's/^BOOST_VERSION=//p' "$top/scripts/libtorrent-source.sh")"
    [ -d "$boost/boost" ] || die "Boost's sources are not in $boost (build-torrent.sh)"

    cat > "$work/toolchain.cmake" <<CMAKE
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_PROCESSOR AMD64)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(Boost_INCLUDE_DIR "$boost" CACHE PATH "")
CMAKE
CMAKE_TOOLCHAIN_FILE="$work/toolchain.cmake" CC=$tool-gcc CXX=$tool-g++ "$ISH_SRC/deps/build-dynarmic.sh" "$work/dynarmic" > "$work/dynarmic.log" 2>&1 || { grep -E 'error|Error' "$work/dynarmic.log" | head -20; tail -5 "$work/dynarmic.log"; die 'dynarmic'; }
else
    export LDFLAGS=-static
fi

# (WORK is left where build.sh has it, in this checkout: from elsewhere the way to the sources would be in the library.)
PATH="$llvm:$PATH" DYNARMIC_BUILD="$work/dynarmic" "$top/Linux/build.sh" "$platform" "$work/out"
cp "$work/out/indium_linux.dll" "$out/"
{ echo 'LIBRARY indium_linux.dll'; echo EXPORTS; $tool-objdump -p "$out/indium_linux.dll" | sed -n 's/^.* \(ilx_[a-z_0-9]*\)$/    \1/p' | sort -u; } > "$work/indium_linux.def"
import_library "$work/indium_linux.def" "$out/indium_linux.lib" indium_linux.dll
leaks="$(strings "$out"/indium_linux.* | grep -F -e "$HOME" -e "$top" -e "$shared" -e "/$(id -un)/" | sort -u | head -5 || true)"
[ -z "$leaks" ] || die "paths of this computer are in it:
$leaks"
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
