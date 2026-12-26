#!/usr/bin/env bash
# On the Linux build machine: builds libindiumcurl.so, libcurl as changed by curl-impersonate: with a browser's fingerprint, which the
# system's cannot take on. The same sources, versions and patches as for Apple's systems (../../scripts/build-curl.sh, read from there).
#
# Swift's FoundationNetworking brings the system's libcurl along. Here every function is renamed (curl_easy_init is indium_curl_easy_init
# in the library; names.h tells the compiler), so neither is ever called in place of the other. Nothing else is shown: BoringSSL has the
# same names as the OpenSSL of others.
#
# The archives have to be in $INDIUM_HOME/downloads; nothing is fetched. The result: $INDIUM_HOME/media/{lib,include}.
# Usage: build-curl.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
APPLE="$INDIUM_ROOT/scripts/build-curl.sh" CACHE="$INDIUM_HOME/downloads" WORK="$INDIUM_HOME/build/curl" OUT="$INDIUM_HOME/media"
SRC="$WORK/src" prefix="$WORK/prefix" headers="$OUT/include/indiumcurl" map="-ffile-prefix-map=$WORK/="
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
CURRENT="$({ cat "${BASH_SOURCE[0]}" "$APPLE"; gcc --version; } | sha256sum | cut -d' ' -f1)"
[[ "${1:-}" != --force && "$(cat "$OUT/lib/curl.fingerprint" 2> /dev/null)" == "$CURRENT" ]] && { echo "libindiumcurl.so is up to date"; exit; }

eval "$(sed -n '/^SOURCES=(/,/^)/p' "$APPLE")"
VERSION="$(sed -n 's/.*curl-impersonate-\([0-9.]*\)\.tar\.gz .*/\1/p' "$APPLE" | head -1)"
[[ ${#SOURCES[@]} -gt 0 && -n "$VERSION" ]] || die "cannot read the sources from $APPLE"
mkdir -p "$SRC" "$prefix" "$OUT/lib"
for source in "${SOURCES[@]}"; do
    read -r name archive sha _ <<< "$source"
    [[ -f "$CACHE/$archive" ]] || die "$archive is not in $CACHE"
    [[ "$(cat "$SRC/$name/.done" 2> /dev/null)" == "$sha" ]] && continue
    echo "$sha  $CACHE/$archive" | sha256sum -c --quiet - || die "$archive is not the file it should be"
    rm -rf "${SRC:?}/$name"; mkdir -p "$SRC/$name"
    tar -xf "$CACHE/$archive" -C "$SRC/$name" --strip-components 1 --no-same-owner
    if [[ -f "$SRC/impersonate/patches/$name.patch" ]]; then
        patch -s -p1 -d "$SRC/$name" < "$SRC/impersonate/patches/$name.patch" || die "$name.patch does not apply"
    fi
    echo "$sha" > "$SRC/$name/.done"
done

part() { # name, folder, targets (or install), arguments
    local part="$1" folder="$2" target="$3"
    shift 3
    { cmake -S "$folder" -B "$WORK/$part" -GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_INSTALL_LIBDIR=lib "-DCMAKE_PREFIX_PATH=$prefix" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF "$@" && cmake --build "$WORK/$part" --target $target; } > "$WORK/$part.log" 2>&1 \
        || { grep -E 'error|Error' "$WORK/$part.log" | head -20; tail -5 "$WORK/$part.log"; die "$part failed: $WORK/$part.log"; }
    log "$part"
}
parts=()
part brotli "$SRC/brotli" install "-DCMAKE_C_FLAGS=$map" -DBROTLI_DISABLE_TESTS=ON -DBROTLI_DISABLE_TOOLS=ON -DBROTLI_BUILD_TOOLS=OFF & parts+=($!)
part zstd "$SRC/zstd/build/cmake" install "-DCMAKE_C_FLAGS=$map" -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF & parts+=($!)
part nghttp2 "$SRC/nghttp2" install "-DCMAKE_C_FLAGS=$map" -DENABLE_LIB_ONLY=ON -DBUILD_STATIC_LIBS=ON -DENABLE_DOC=OFF -DCMAKE_DISABLE_FIND_PACKAGE_Libnghttp3=ON & parts+=($!)
part boringssl "$SRC/boringssl" "ssl crypto" "-DCMAKE_C_FLAGS=$map -w" "-DCMAKE_CXX_FLAGS=$map -w" "-DCMAKE_ASM_FLAGS=$map" & parts+=($!)
for one in "${parts[@]}"; do wait "$one"; done
ssl="$(find "$WORK/boringssl" -name libssl.a | head -1)" crypto="$(find "$WORK/boringssl" -name libcrypto.a | head -1)" off=()
for protocol in DICT FILE FTP GOPHER IMAP IPFS LDAP LDAPS MQTT POP3 RTSP SMTP TELNET TFTP WEBSOCKETS NETRC; do off+=("-DCURL_DISABLE_$protocol=ON"); done
part curl "$SRC/curl" "libcurl_static" "-DCMAKE_C_FLAGS=$map -I$prefix/include" \
    -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF "${off[@]}" "-DCURL_IMPERSONATE_VERSION=$VERSION" \
    -DCURL_USE_OPENSSL=ON "-DOPENSSL_INCLUDE_DIR=$SRC/boringssl/include" "-DOPENSSL_SSL_LIBRARY=$ssl" "-DOPENSSL_CRYPTO_LIBRARY=$crypto" -DOPENSSL_USE_STATIC_LIBS=ON \
    -DHAVE_BORINGSSL=1 -DHAVE_AWSLC=0 -DHAVE_LIBRESSL=0 -DHAVE_DES_ECB_ENCRYPT=1 -DHAVE_SSL_SET0_WBIO=1 -DHAVE_SSL_SET1_ECH_CONFIG_LIST=1 -DHAVE_OPENSSL_SRP=0 \
    -DUSE_ECH=ON -DUSE_LIBIDN2=OFF -DUSE_NGHTTP2=ON -DUSE_NGTCP2=OFF -DCURL_BROTLI=ON -DCURL_ZSTD=ON \
    "-DNGHTTP2_INCLUDE_DIR=$prefix/include" "-DNGHTTP2_LIBRARY=$prefix/lib/libnghttp2.a" "-DZSTD_INCLUDE_DIR=$prefix/include" "-DZSTD_LIBRARY=$prefix/lib/libzstd.a" \
    "-DBROTLI_INCLUDE_DIR=$prefix/include" "-DBROTLIDEC_LIBRARY=$prefix/lib/libbrotlidec.a" "-DBROTLICOMMON_LIBRARY=$prefix/lib/libbrotlicommon.a" \
    -DENABLE_ARES=OFF -DENABLE_THREADED_RESOLVER=ON -DCURL_USE_PKGCONFIG=OFF -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DUSE_LIBRTMP=OFF -DCURL_USE_GSSAPI=OFF \
    -DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none -DCURL_CA_FALLBACK=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF -DENABLE_CURL_MANUAL=OFF

rm -rf "$headers"; mkdir -p "$headers"
cp "$SRC"/curl/include/curl/*.h "$headers/"
library="$(find "$WORK/curl/lib" -name 'libcurl*.a' | head -1)" names="$WORK/names"
# Every function the headers declare and the library has.
comm -12 <(nm --defined-only --extern-only --format=just-symbols "$library" 2> /dev/null | grep '^curl_' | sort -u) \
    <(grep -ohE '\bcurl_[a-z0-9_]+' "$headers"/{curl,easy,multi,urlapi,options,header,websockets}.h | sort -u) > "$names"
grep -qx curl_easy_impersonate "$names" || die "libcurl cannot take on a browser's fingerprint"
sed 's/.*/& indium_&/' "$names" > "$WORK/renamed"
objcopy "--redefine-syms=$WORK/renamed" "$library" "$WORK/libcurl-renamed.a"
{ echo '// Made by LinuxApp/scripts/build-curl.sh: what the functions are called in libindiumcurl.so.'; echo '#pragma once'; echo '#include "curl.h"'
  sed 's/.*/extern __typeof__(&) & __asm__("indium_&");/' "$names"; } > "$headers/names.h"
echo '{ global: indium_curl_*; local: *; };' > "$WORK/exports"
g++ -shared -o "$OUT/lib/libindiumcurl.so" -Wl,-soname,libindiumcurl.so -Wl,--no-undefined -Wl,--whole-archive "$WORK/libcurl-renamed.a" -Wl,--no-whole-archive "$ssl" "$crypto" \
    "$prefix"/lib/lib{nghttp2,zstd,brotlidec,brotlicommon}.a -static-libstdc++ -static-libgcc "-Wl,--version-script=$WORK/exports" -Wl,--gc-sections -Wl,-Bsymbolic -Wl,-s -lz -lpthread
[[ -z "$(nm -D --defined-only --format=just-symbols "$OUT/lib/libindiumcurl.so" | grep -v '^indium_curl_')" ]] || die "the library shows more than it should"
echo "$CURRENT" > "$OUT/lib/curl.fingerprint"
log "$OUT/lib/libindiumcurl.so: $(($(stat -c %s "$OUT/lib/libindiumcurl.so") / 1024)) KB, $(wc -l < "$names") functions, needs $(objdump -p "$OUT/lib/libindiumcurl.so" | awk '/NEEDED/ {print $2}' | tr '\n' ' ')"
