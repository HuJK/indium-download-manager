#!/usr/bin/env bash
# On the Linux build machine: builds libindiumtorrent.so: libtorrent-rasterbar and the C bridge (Packages/TorrentKit/Bridge). The same as
# ../../scripts/build-libtorrent.sh makes for Apple's systems, from the same sources with the same changes (both are read from ../../scripts/libtorrent-source.sh),
# except that OpenSSL is the system's.
#
# The archives have to be in $INDIUM_HOME/downloads; nothing is fetched. The result: $INDIUM_HOME/media/lib.
# Usage: build-libtorrent.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"

APPLE="$INDIUM_ROOT/scripts/libtorrent-source.sh" BRIDGE="$INDIUM_ROOT/Packages/TorrentKit/Bridge" GATE="$INDIUM_ROOT/Packages/NativeGate"
CACHE="$INDIUM_HOME/downloads" WORK="$INDIUM_HOME/build/libtorrent" OUT="$INDIUM_HOME/media/lib"
SRC="$WORK/src"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
CURRENT="$({ cat "${BASH_SOURCE[0]}" "$APPLE" "$BRIDGE"/* "$GATE"/gate*; g++ --version; pkg-config --modversion libssl; } | sha256sum | cut -d' ' -f1)"
[[ "${1:-}" != --force && "$(cat "$OUT/torrent.fingerprint" 2> /dev/null)" == "$CURRENT" ]] && { echo "libindiumtorrent.so is up to date"; exit; }

eval "$(grep -E '^(LT|BOOST)_(VERSION|SHA256)=' "$APPLE")"
LT_SRC="$SRC/libtorrent-rasterbar-$LT_VERSION" BOOST_ROOT="$SRC/boost-$BOOST_VERSION"
mkdir -p "$SRC" "$OUT"
unpack() { # archive, sha256, folder, what of it
    [[ -f "$3/.extracted-$2" ]] && return
    [[ -f "$CACHE/$1" ]] || die "$1 is not in $CACHE"
    echo "$2  $CACHE/$1" | sha256sum -c --quiet - || die "$1 is not the file it should be"
    rm -rf "${3:?}"
    tar -xf "$CACHE/$1" -C "$SRC" ${4:+"$4"}
    touch "$3/.extracted-$2"
    log "unpacked $1"
}
unpack "libtorrent-rasterbar-$LT_VERSION.tar.gz" "$LT_SHA256" "$LT_SRC" &
unpack "boost-$BOOST_VERSION-b2-nodocs.tar.xz" "$BOOST_SHA256" "$BOOST_ROOT" "boost-$BOOST_VERSION/boost" &
wait
# What the libraries do by themselves goes through the app.
changes="$(sed -n '/^# What a library does by itself goes through the app/,/^if \[\[ ! -f "\$OPENSSL_SRC/p' "$APPLE" | sed '$d')"
[[ "$changes" == *indium_filter* ]] || die "the changes are not where they were: check $APPLE"
eval "$changes"
# The same for what only Linux's part has: no symbolic links, which may lead out of a torrent's own folder.
config="$LT_SRC/include/libtorrent/config.hpp"
perl -pi -e 's/^#define TORRENT_HAS_SYMLINK 1$/#define TORRENT_HAS_SYMLINK 0 \/\/ not on Linux either/' "$config"
! grep -qE '^#define TORRENT_HAS_SYMLINK 1' "$config" || die "libtorrent still makes symbolic links"

eval "$(sed -n '/^COMMON_ARGS=(/,/^)/p' "$APPLE")"
ARGS=()
for arg in "${COMMON_ARGS[@]}"; do [[ "$arg" == -DOPENSSL_USE_STATIC_LIBS=* ]] || ARGS+=("$arg"); done
cmake -S "$BRIDGE" -B "$WORK/build" "${ARGS[@]}" -DCMAKE_POSITION_INDEPENDENT_CODE=ON "-DCMAKE_CXX_FLAGS=-w -U_FORTIFY_SOURCE -I$BRIDGE -I$GATE -include $GATE/gate.h -ffile-prefix-map=$WORK/=" -DCMAKE_C_FLAGS=-w \
    > "$WORK/configure.log" 2>&1 || { tail -30 "$WORK/configure.log"; die "configure failed: $WORK/configure.log"; }
log "compiling"
cmake --build "$WORK/build" --target ltbridge torrent-rasterbar -j "$(nproc)" > "$WORK/build.log" 2>&1 || { grep -E 'error' "$WORK/build.log" | head -20; die "build failed: $WORK/build.log"; }
grep -q TORRENT_USE_OPENSSL "$WORK/build/build.ninja" || die "libtorrent did not pick up OpenSSL"
library="$WORK/build/libtorrent/libtorrent-rasterbar.a"
# Nothing of libtorrent's reaches the system around the app. (Left are reading /dev/urandom, and whether a drive in /sys/block turns.)
around="$(nm -A -u "$library" 2> /dev/null | grep -E ' U (open|openat|fopen|opendir|mkdir|rename|link|linkat|symlink|unlink|remove|connect|accept|accept4|sendto|sendmsg|recvfrom|recvmsg|getaddrinfo|gethostbyname)(64)?$' | grep -v ':drive_info.cpp.o:' || true)"
[[ -z "$around" ]] || die "calls that do not go through the app:"$'\n'"$around"
printf '{ global: %s local: *; };\n' "$(grep -oE '\bltb_[a-z0-9_]+\(' "$BRIDGE/ltbridge.h" | tr -d '(' | sort -u | sed 's/$/;/' | tr '\n' ' ')" > "$WORK/exports"
g++ -shared -o "$WORK/libindiumtorrent.so" -Wl,-soname,libindiumtorrent.so -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections -Wl,--version-script="$WORK/exports" -static-libstdc++ -static-libgcc \
    -Wl,--whole-archive "$WORK/build/libltbridge.a" -Wl,--no-whole-archive "$library" -lssl -lcrypto -lpthread
strip --strip-unneeded -o "$OUT/libindiumtorrent.so" "$WORK/libindiumtorrent.so"
echo "$CURRENT" > "$OUT/torrent.fingerprint"
log "$OUT/libindiumtorrent.so: $(($(stat -c %s "$OUT/libindiumtorrent.so") / 1024)) KB, needs $(objdump -p "$OUT/libindiumtorrent.so" | awk '/NEEDED/ {print $2}' | tr '\n' ' ')"
