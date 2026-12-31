#!/usr/bin/env bash
# Builds BitTorrent for Android on the Linux build machine: libindiumtorrent.so, with libtorrent, OpenSSL and the C bridge
# (../../Packages/TorrentKit/Bridge). The sources, what is changed in them and how they are configured are the same as for
# Apple's systems (../../scripts/libtorrent-source.sh).
#
# The archives have to be in $INDIUM_HOME/downloads/torrent; nothing is fetched. The result: $INDIUM_HOME/torrent/arm64-v8a/lib.
# Usage: build-libtorrent.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"

ROOT="$INDIUM_ROOT" CACHE="$INDIUM_HOME/downloads/torrent" WORK="$INDIUM_HOME/build/torrent" OUT="$INDIUM_HOME/torrent/arm64-v8a"
SRC="$WORK/src" BRIDGE="$ROOT/Packages/TorrentKit/Bridge" GATE="$ROOT/Packages/NativeGate" API="${ANDROID_MIN:-29}" JOBS="$(nproc)"
BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin"
log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

CURRENT="$({ cat "${BASH_SOURCE[0]}" "$ROOT/scripts/libtorrent-source.sh" "$BRIDGE"/* "$GATE"/gate.*; echo "$NDK_VERSION $API"; } | sha256sum | cut -d' ' -f1)"
[[ "${1:-}" != --force && "$(cat "$OUT/fingerprint" 2> /dev/null)" == "$CURRENT" ]] && { echo "libindiumtorrent.so is up to date"; exit; }
eval "$(grep -E '^(LT|BOOST|OPENSSL)_(VERSION|URL)=' "$ROOT/scripts/libtorrent-source.sh")"
for archive in "$LT_URL" "$BOOST_URL" "$OPENSSL_URL"; do [[ -f "$CACHE/$(basename "$archive")" ]] || die "$(basename "$archive") is not in $CACHE"; done
mkdir -p "$OUT/lib"
. "$ROOT/scripts/libtorrent-source.sh"

ssl="$WORK/openssl"
# It writes its options into itself, and where it is to be installed: no place of this machine, so nothing of this folder's.
# (The sources it names from its build folder.)
nowhere=/nonexistent/openssl
options=(android-arm64 "-D__ANDROID_API__=$API" "${OPENSSL_OPTIONS[@]}" "--prefix=$nowhere" -fvisibility=hidden)
if [[ "$(cat "$ssl/done" 2> /dev/null)" != "$OPENSSL_SHA256 $NDK_VERSION ${options[*]}" ]]; then
    log OpenSSL
    rm -rf "$ssl"
    mkdir -p "$ssl/build"
    (cd "$ssl/build" && export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME" PATH="$BIN:$PATH" \
        && perl "$OPENSSL_SRC/Configure" "${options[@]}" \
        && make -j "$JOBS" build_libs && make install_dev "DESTDIR=$ssl/install") > "$ssl/log" 2>&1 || { tail -30 "$ssl/log"; die "OpenSSL failed: $ssl/log"; }
    echo "$OPENSSL_SHA256 $NDK_VERSION ${options[*]}" > "$ssl/done"
fi
installed="$ssl/install$nowhere"

log libtorrent
build="$WORK/arm64-v8a"
cmake -S "$BRIDGE" -B "$build" "${COMMON_ARGS[@]}" "-DCMAKE_TOOLCHAIN_FILE=$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" -DANDROID_ABI=arm64-v8a "-DANDROID_PLATFORM=android-$API" \
    -DANDROID_STL=c++_shared "-DCMAKE_CXX_FLAGS_MINSIZEREL=-Os -DNDEBUG -U_FORTIFY_SOURCE -ffile-prefix-map=$WORK/=" "-DOPENSSL_ROOT_DIR=$installed" "-DOPENSSL_INCLUDE_DIR=$installed/include" "-DOPENSSL_SSL_LIBRARY=$installed/lib/libssl.a" "-DOPENSSL_CRYPTO_LIBRARY=$installed/lib/libcrypto.a" \
    > "$WORK/configure.log" 2>&1 || { tail -30 "$WORK/configure.log"; die "configure failed: $WORK/configure.log"; }
cmake --build "$build" --target ltbridge torrent-rasterbar -j "$JOBS" > "$WORK/build.log" 2>&1 || { grep -E 'error:' "$WORK/build.log" | head -20; die "build failed: $WORK/build.log"; }
grep -q TORRENT_USE_OPENSSL "$build/build.ninja" || die "libtorrent did not pick up OpenSSL"
library="$build/libtorrent/libtorrent-rasterbar.a"
# Nothing of libtorrent's reaches the system around the app: only /sys/block is read (drive_info.cpp), to know what kind of disk
# it is, and /dev/urandom.
around="$("$BIN/llvm-nm" -A -u "$library" 2> /dev/null | grep -E ' (open|open64|openat|fopen|opendir|mkdir|rename|link|linkat|symlink|unlink|remove|connect|accept|accept4|sendto|sendmsg|sendmmsg|recvfrom|recvmsg|recvmmsg|getaddrinfo|gethostbyname|__open_2)$' | grep -v :drive_info.cpp.o: || true)"
[[ -z "$around" ]] || die "calls that do not go through the app:"$'\n'"$around"

printf '{ global: ltb_*; local: *; };\n' > "$WORK/exports"
"$BIN/aarch64-linux-android$API-clang++" -shared -o "$WORK/libindiumtorrent.so" -Wl,-soname,libindiumtorrent.so -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections "-Wl,--version-script=$WORK/exports" -Wl,-z,max-page-size=16384 \
    -Wl,--whole-archive "$build/libltbridge.a" -Wl,--no-whole-archive "$library" "$installed/lib/libssl.a" "$installed/lib/libcrypto.a"
"$BIN/llvm-strip" --strip-unneeded -o "$OUT/lib/libindiumtorrent.so" "$WORK/libindiumtorrent.so"
echo "$CURRENT" > "$OUT/fingerprint"
printf 'libindiumtorrent.so: %s KB\n' "$(($(stat -c %s "$OUT/lib/libindiumtorrent.so") / 1024))"
