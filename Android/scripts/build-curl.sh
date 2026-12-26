#!/usr/bin/env bash
# Builds libcurl for Android on the Linux build machine: libindiumcurl.so for arm64 and x86_64, with their headers, in
# $INDIUM_HOME/curl/<abi>. The same sources, versions and patches as on iOS (scripts/build-curl.sh, read from there).
#
# Swift's FoundationNetworking for Android brings a libcurl of its own and shows its functions. Here every function is
# renamed (curl_easy_init is indium_curl_easy_init in the library; names.h tells the compiler), so neither is ever
# called in place of the other. Nothing else is shown: BoringSSL has the same names as the OpenSSL of others.
#
# Certificates: Android has no interface a library could ask, the app hands them over (CurlTransport.Options.caBundle).
#
# Usage: build-curl.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
API="${ANDROID_MIN:-29}"
CACHE="$INDIUM_HOME/downloads/curl" WORK="$INDIUM_HOME/build/curl" OUT="$INDIUM_HOME/curl"
SRC="$WORK/src" BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

IOS="$INDIUM_ROOT/scripts/build-curl.sh"
eval "$(sed -n '/^SOURCES=(/,/^)/p' "$IOS")"
VERSION="$(sed -n 's/.*curl-impersonate-\([0-9.]*\)\.tar\.gz .*/\1/p' "$IOS" | head -1)"
[[ ${#SOURCES[@]} -gt 0 && -n "$VERSION" ]] || die "cannot read the sources from scripts/build-curl.sh"

# The local proxy's TLS and decoding (DMSockets), which takes BoringSSL and Brotli out of here.
CTLS="$INDIUM_ROOT/Packages/DMSockets/Sources/CTLS"
CURRENT="$({ cat "${BASH_SOURCE[0]}" "$CTLS"/*.c "$CTLS"/include/ctls.h; printf '%s\n' "${SOURCES[@]}" "$NDK_VERSION" "$API"; } | sha256sum | cut -d' ' -f1)"
if [[ "${1:-}" != --force && "$(cat "$OUT/fingerprint" 2> /dev/null)" == "$CURRENT" ]]; then echo "libindiumcurl is up to date"; exit 0; fi

mkdir -p "$CACHE" "$SRC"
for source in "${SOURCES[@]}"; do
    read -r name archive sha url <<< "$source"
    if [[ ! -f "$CACHE/$archive" ]]; then
        log "Downloading $archive"
        curl -fsSL --retry 3 -o "$CACHE/$archive.part" "$url"
        mv "$CACHE/$archive.part" "$CACHE/$archive"
    fi
    echo "$sha  $CACHE/$archive" | sha256sum -c --quiet - || die "$archive is not the file it should be"
    if [[ "$(cat "$SRC/$name/.done" 2> /dev/null)" != "$sha" ]]; then
        rm -rf "${SRC:?}/$name"
        mkdir -p "$SRC/$name"
        tar -xf "$CACHE/$archive" -C "$SRC/$name" --strip-components 1 --no-same-owner
        if [[ -f "$SRC/impersonate/patches/$name.patch" ]]; then
            patch -s -p1 -d "$SRC/$name" < "$SRC/impersonate/patches/$name.patch" || die "$name.patch does not apply"
        fi
        echo "$sha" > "$SRC/$name/.done"
    fi
done

build() { # abi, target
    local abi="$1" target="$2" build="$WORK/$1" map="-ffile-prefix-map=$WORK/="
    local prefix="$build/prefix" lib="$OUT/$abi/lib" headers="$OUT/$abi/include/indiumcurl"
    mkdir -p "$prefix"
    local common=(-GNinja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_TOOLCHAIN_FILE=$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake"
        "-DANDROID_ABI=$abi" "-DANDROID_PLATFORM=android-$API" -DANDROID_STL=c++_static
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_INSTALL_LIBDIR=lib "-DCMAKE_PREFIX_PATH=$prefix"
        "-DCMAKE_FIND_ROOT_PATH=$prefix" -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF)
    part() { # name, folder, targets (or install), arguments
        local part="$1" folder="$2" target="$3"
        shift 3
        log "$abi: $part"
        { cmake -S "$folder" -B "$build/$part" "${common[@]}" "$@" && nice cmake --build "$build/$part" --target $target; } > "$build/$part.log" 2>&1 \
            || { grep -E 'error|Error' "$build/$part.log" | head -20; tail -5 "$build/$part.log"; die "$part failed for $abi: $build/$part.log"; }
    }
    part brotli "$SRC/brotli" install "-DCMAKE_C_FLAGS=$map" -DBROTLI_DISABLE_TESTS=ON -DBROTLI_DISABLE_TOOLS=ON -DBROTLI_BUILD_TOOLS=OFF
    part zstd "$SRC/zstd/build/cmake" install "-DCMAKE_C_FLAGS=$map" -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF
    part nghttp2 "$SRC/nghttp2" install "-DCMAKE_C_FLAGS=$map" -DENABLE_LIB_ONLY=ON -DBUILD_STATIC_LIBS=ON -DENABLE_DOC=OFF -DCMAKE_DISABLE_FIND_PACKAGE_Libnghttp3=ON
    part boringssl "$SRC/boringssl" "ssl crypto" "-DCMAKE_C_FLAGS=$map -Wno-macro-redefined" "-DCMAKE_CXX_FLAGS=$map -Wno-macro-redefined" "-DCMAKE_ASM_FLAGS=$map"
    local ssl crypto off=() protocol
    ssl="$(find "$build/boringssl" -name libssl.a | head -1)"
    crypto="$(find "$build/boringssl" -name libcrypto.a | head -1)"
    for protocol in DICT FILE FTP GOPHER IMAP IPFS LDAP LDAPS MQTT POP3 RTSP SMTP TELNET TFTP WEBSOCKETS NETRC; do off+=("-DCURL_DISABLE_$protocol=ON"); done
    part curl "$SRC/curl" "libcurl_static" "-DCMAKE_C_FLAGS=$map -I$prefix/include" \
        -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF "${off[@]}" "-DCURL_IMPERSONATE_VERSION=$VERSION" \
        -DCURL_USE_OPENSSL=ON "-DOPENSSL_INCLUDE_DIR=$SRC/boringssl/include" "-DOPENSSL_SSL_LIBRARY=$ssl" "-DOPENSSL_CRYPTO_LIBRARY=$crypto" -DOPENSSL_USE_STATIC_LIBS=ON \
        -DHAVE_BORINGSSL=1 -DHAVE_AWSLC=0 -DHAVE_LIBRESSL=0 -DHAVE_DES_ECB_ENCRYPT=1 -DHAVE_SSL_SET0_WBIO=1 -DHAVE_SSL_SET1_ECH_CONFIG_LIST=1 -DHAVE_OPENSSL_SRP=0 \
        -DUSE_ECH=ON -DUSE_LIBIDN2=OFF -DUSE_NGHTTP2=ON -DUSE_NGTCP2=OFF -DCURL_BROTLI=ON -DCURL_ZSTD=ON \
        "-DNGHTTP2_INCLUDE_DIR=$prefix/include" "-DNGHTTP2_LIBRARY=$prefix/lib/libnghttp2.a" "-DZSTD_INCLUDE_DIR=$prefix/include" "-DZSTD_LIBRARY=$prefix/lib/libzstd.a" \
        "-DBROTLI_INCLUDE_DIR=$prefix/include" "-DBROTLIDEC_LIBRARY=$prefix/lib/libbrotlidec.a" "-DBROTLICOMMON_LIBRARY=$prefix/lib/libbrotlicommon.a" \
        -DENABLE_ARES=OFF -DENABLE_THREADED_RESOLVER=ON -DCURL_USE_PKGCONFIG=OFF -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DUSE_LIBRTMP=OFF \
        -DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none -DCURL_CA_FALLBACK=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF -DENABLE_CURL_MANUAL=OFF

    log "$abi: libindiumcurl.so"
    rm -rf "${OUT:?}/$abi"
    mkdir -p "$lib" "$headers"
    cp "$SRC"/curl/include/curl/*.h "$headers/"
    local library names="$build/names"
    library="$(find "$build/curl/lib" -name 'libcurl*.a' | head -1)"
    # Every function the headers declare and the library has.
    comm -12 <("$BIN/llvm-nm" --defined-only --extern-only --format=just-symbols "$library" 2> /dev/null | grep '^curl_' | sort -u) \
        <(grep -ohE '\bcurl_[a-z0-9_]+' "$headers"/{curl,easy,multi,urlapi,options,header,websockets}.h | sort -u) > "$names"
    grep -qx curl_easy_impersonate "$names" || die "libcurl cannot take on a browser's fingerprint"
    sed 's/.*/& indium_&/' "$names" > "$build/renamed"
    "$BIN/llvm-objcopy" "--redefine-syms=$build/renamed" "$library" "$build/libcurl-renamed.a"
    { echo '// Made by Android/scripts/build-curl.sh: what the functions are called in libindiumcurl.so.'; echo '#pragma once'; echo '#include "curl.h"'
      sed 's/.*/extern __typeof__(&) & __asm__("indium_&");/' "$names"; } > "$headers/names.h"
    # (DMSockets' manifest looks for this header to know that it is in here.)
    cp "$CTLS/include/ctls.h" "$headers/"
    local part
    for part in tls decode; do
        "$BIN/clang" "--target=$target$API" -c -O2 -fPIC -ffunction-sections -Wall -Wextra -Werror "-ffile-prefix-map=$CTLS/=" -I "$CTLS/include" -I "$SRC/boringssl/include" -I "$prefix/include" "$CTLS/$part.c" -o "$build/$part.o"
    done
    printf '{ global: indium_curl_*; %s local: *; };\n' "$(grep -oE '\bindium_[a-z_]+\(' "$CTLS/include/ctls.h" | tr -d '(' | sort -u | sed 's/$/;/' | tr '\n' ' ')" > "$build/exports"
    "$BIN/clang++" "--target=$target$API" -shared -o "$lib/libindiumcurl.so" -Wl,-soname,libindiumcurl.so -Wl,--no-undefined \
        "$build/tls.o" "$build/decode.o" -Wl,--whole-archive "$build/libcurl-renamed.a" -Wl,--no-whole-archive "$ssl" "$crypto" "$prefix"/lib/libnghttp2.a "$prefix"/lib/libzstd.a \
        "$prefix"/lib/libbrotlidec.a "$prefix"/lib/libbrotlicommon.a -static-libstdc++ "-Wl,--version-script=$build/exports" -Wl,--gc-sections -Wl,-s -lz -llog
    [[ -z "$("$BIN/llvm-nm" -D --defined-only --format=just-symbols "$lib/libindiumcurl.so" | grep -vE '^indium_(curl|tls|decoder?|certificate)(_|$)')" ]] || die "the library shows more than it should"
    printf '%s: %s KB, %s functions\n' "$abi" "$(($(stat -c %s "$lib/libindiumcurl.so") / 1024))" "$(wc -l < "$names")"
}
build arm64-v8a aarch64-linux-android & first=$!
build x86_64 x86_64-linux-android & second=$!
wait $first; wait $second
echo "$CURRENT" > "$OUT/fingerprint"
