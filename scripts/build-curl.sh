#!/usr/bin/env bash
# Builds libcurl as curl-impersonate changes it (MIT), with BoringSSL, nghttp2, Brotli and Zstandard, into
# Vendor/IndiumCurl.xcframework: iOS, the simulator and macOS (for `swift test`), all arm64. Both editions have it;
# Packages/DMCurl uses it for requests with a proxy, a browser's fingerprint or any certificate.
#
# One dynamic framework per platform, which shows nothing but curl's own functions: BoringSSL has the same names as
# the OpenSSL that libtorrent brings, and the two must not meet. HTTP and HTTPS only; names are looked up by the
# system (getaddrinfo), certificates are judged by the system (SecTrust).
#
# Sources come from the projects' own release locations and are checked against the sha256 below; downloads are kept
# in Vendor/.cache. Nothing is done when this script and Xcode are unchanged since the last build.
#
# Usage: scripts/build-curl.sh [--force] [--clean]
set -euo pipefail

# The versions and patches of one curl-impersonate release belong together (its CMakeLists.txt).
SOURCES=(
    "impersonate curl-impersonate-2.4.2.tar.gz 9f8343a4f43f552e25bfbaee609d1d84257aec47ead58828667fd0eaa88d9bd7 https://github.com/lexiforest/curl-impersonate/archive/refs/tags/v2.4.2.tar.gz"
    "curl curl-8.23.0.tar.gz d0605d5883124ef5ae64c6d2b307e1417c482b362583b57491fdf37d9a99a792 https://github.com/curl/curl/archive/refs/tags/curl-8_23_0.tar.gz"
    "boringssl boringssl-156c7b75ae9b.tar.gz 4cbd70611e6400616fd5a58f42e19e7bafd568c674ecb3a6418c43ae1e3ac93b https://github.com/google/boringssl/archive/156c7b75ae9b8c3b3f847acf264f17594c3859fb.tar.gz"
    "brotli brotli-1.2.1.tar.gz 98d35d11a78dc453aebb7d10c3748f3f73ff78c8267c0dc697b8631f67bf7e8f https://github.com/google/brotli/archive/refs/tags/v1.2.1.tar.gz"
    "nghttp2 nghttp2-1.63.0.tar.bz2 607b174554d22a828bc532d1d734fe0f729b5d5ed207f2f12e96a62e83f29c55 https://github.com/nghttp2/nghttp2/releases/download/v1.63.0/nghttp2-1.63.0.tar.bz2"
    "zstd zstd-1.6.0.tar.gz 2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8 https://github.com/facebook/zstd/releases/download/v1.6.0/zstd-1.6.0.tar.gz"
)
CURL_VERSION=8.23.0
IOS_MIN=17.0
MACOS_MIN=14.0

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="$ROOT/Vendor/.cache"
WORK="$ROOT/Vendor/.build-curl"
SRC="$WORK/src"
OUT="$ROOT/Vendor/IndiumCurl.xcframework"
JOBS="$(sysctl -n hw.ncpu)"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '\033[1m==> %s\033[0m\n' "$*"; }
for tool in cmake ninja xcrun xcodebuild curl shasum patch; do command -v "$tool" > /dev/null || die "$tool is required (cmake and ninja: brew install cmake ninja)"; done

FORCE=0
for option in "$@"; do
    case "$option" in
        --force) FORCE=1 ;;
        --clean) rm -rf "${WORK:?}" ;;
        *) die "unknown option: $option" ;;
    esac
done
CURRENT="$({ cat "${BASH_SOURCE[0]}"; xcodebuild -version; } | shasum -a 256 | cut -d' ' -f1)"
if [[ $FORCE == 0 && -d "$OUT" && "$(cat "$WORK/fingerprint" 2> /dev/null)" == "$CURRENT" ]]; then
    echo "IndiumCurl.xcframework is up to date"
    exit 0
fi

# --- sources ---------------------------------------------------------------------------
mkdir -p "$CACHE" "$SRC"
for source in "${SOURCES[@]}"; do
    read -r name archive sha url <<< "$source"
    if [[ ! -f "$CACHE/$archive" ]]; then
        log "Downloading $archive"
        curl -fsSL --retry 3 -o "$CACHE/$archive.part" "$url"
        mv "$CACHE/$archive.part" "$CACHE/$archive"
    fi
    [[ "$(shasum -a 256 "$CACHE/$archive" | cut -d' ' -f1)" == "$sha" ]] || die "$archive is not the file it should be"
    if [[ "$(cat "$SRC/$name/.done" 2> /dev/null)" != "$sha" ]]; then
        rm -rf "${SRC:?}/$name"
        mkdir -p "$SRC/$name"
        tar -xf "$CACHE/$archive" -C "$SRC/$name" --strip-components 1
        # The first source is the one with the patches.
        if [[ -f "$SRC/impersonate/patches/$name.patch" ]]; then
            patch -s -p1 -d "$SRC/$name" < "$SRC/impersonate/patches/$name.patch" || die "$name.patch does not apply"
        fi
        echo "$sha" > "$SRC/$name/.done"
    fi
done

# --- one framework per platform --------------------------------------------------------
build() { # name, sdk, target triple, cmake arguments
    local name="$1" sdk="$2" triple="$3"
    shift 3
    # `map`: the libraries name their files in their messages, and where this Mac keeps them is nobody's business.
    local build="$WORK/$name" prefix="$WORK/$name/prefix" sysroot map="-ffile-prefix-map=$WORK/="
    sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    mkdir -p "$prefix"
    local common=(-GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 "-DCMAKE_OSX_SYSROOT=$sysroot" "$@"
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_INSTALL_LIBDIR=lib "-DCMAKE_PREFIX_PATH=$prefix"
        "-DCMAKE_FIND_ROOT_PATH=$prefix" "-DCMAKE_IGNORE_PREFIX_PATH=/usr/local;/opt/homebrew" -DCMAKE_MACOSX_BUNDLE=OFF -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF
        -DCMAKE_NO_SYSTEM_FROM_IMPORTED=ON -DCMAKE_INCLUDE_SYSTEM_FLAG_C=-I)
    part() { # name, folder, targets (or install), arguments
        local part="$1" folder="$2" target="$3"
        shift 3
        log "$name: $part"
        { cmake -S "$folder" -B "$build/$part" "${common[@]}" "$@" && cmake --build "$build/$part" --parallel "$JOBS" --target $target; } > "$build/$part.log" 2>&1 \
            || { grep -E 'error|Error' "$build/$part.log" | head -20; tail -5 "$build/$part.log"; die "$part failed for $name: $build/$part.log"; }
    }
    part brotli "$SRC/brotli" install "-DCMAKE_C_FLAGS=$map" -DBROTLI_DISABLE_TESTS=ON -DBROTLI_DISABLE_TOOLS=ON -DBROTLI_BUILD_TOOLS=OFF
    part zstd "$SRC/zstd/build/cmake" install "-DCMAKE_C_FLAGS=$map" -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF
    part nghttp2 "$SRC/nghttp2" install "-DCMAKE_C_FLAGS=$map" -DENABLE_LIB_ONLY=ON -DBUILD_STATIC_LIBS=ON -DENABLE_DOC=OFF -DCMAKE_DISABLE_FIND_PACKAGE_Libnghttp3=ON
    part boringssl "$SRC/boringssl" "ssl crypto" "-DCMAKE_C_FLAGS=$map -Wno-macro-redefined" "-DCMAKE_CXX_FLAGS=$map -Wno-macro-redefined" "-DCMAKE_ASM_FLAGS=$map"
    local ssl crypto
    ssl="$(find "$build/boringssl" -name libssl.a | head -1)"
    crypto="$(find "$build/boringssl" -name libcrypto.a | head -1)"
    # Nothing but http and https.
    local off=() protocol
    for protocol in DICT FILE FTP GOPHER IMAP IPFS LDAP LDAPS MQTT POP3 RTSP SMTP TELNET TFTP WEBSOCKETS NETRC; do off+=("-DCURL_DISABLE_$protocol=ON"); done
    part curl "$SRC/curl" "libcurl_static" "-DCMAKE_C_FLAGS=$map -I$prefix/include" \
        -DCMAKE_PROJECT_CURL_INCLUDE= -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF "${off[@]}" -DCURL_IMPERSONATE_VERSION=2.4.2 \
        -DCURL_USE_OPENSSL=ON "-DOPENSSL_INCLUDE_DIR=$SRC/boringssl/include" "-DOPENSSL_SSL_LIBRARY=$ssl" "-DOPENSSL_CRYPTO_LIBRARY=$crypto" -DOPENSSL_USE_STATIC_LIBS=ON \
        -DHAVE_BORINGSSL=1 -DHAVE_AWSLC=0 -DHAVE_LIBRESSL=0 -DHAVE_DES_ECB_ENCRYPT=1 -DHAVE_SSL_SET0_WBIO=1 -DHAVE_SSL_SET1_ECH_CONFIG_LIST=1 -DHAVE_OPENSSL_SRP=0 \
        -DUSE_ECH=ON -DUSE_APPLE_SECTRUST=ON -DUSE_APPLE_IDN=ON -DUSE_LIBIDN2=OFF -DUSE_NGHTTP2=ON -DUSE_NGTCP2=OFF -DCURL_BROTLI=ON -DCURL_ZSTD=ON \
        "-DNGHTTP2_INCLUDE_DIR=$prefix/include" "-DNGHTTP2_LIBRARY=$prefix/lib/libnghttp2.a" "-DZSTD_INCLUDE_DIR=$prefix/include" "-DZSTD_LIBRARY=$prefix/lib/libzstd.a" \
        "-DBROTLI_INCLUDE_DIR=$prefix/include" "-DBROTLIDEC_LIBRARY=$prefix/lib/libbrotlidec.a" "-DBROTLICOMMON_LIBRARY=$prefix/lib/libbrotlicommon.a" \
        -DENABLE_ARES=OFF -DENABLE_THREADED_RESOLVER=ON -DCURL_USE_PKGCONFIG=OFF -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DUSE_LIBRTMP=OFF \
        -DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none -DCURL_CA_FALLBACK=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF -DENABLE_CURL_MANUAL=OFF

    log "$name: IndiumCurl.framework"
    local framework="$build/IndiumCurl.framework" binary headers modules plist id=@rpath/IndiumCurl.framework/IndiumCurl
    rm -rf "${framework:?}"
    if [[ "$sdk" == macosx ]]; then
        binary="$framework/Versions/A/IndiumCurl" headers="$framework/Versions/A/Headers" modules="$framework/Versions/A/Modules" plist="$framework/Versions/A/Resources/Info.plist"
        id=@rpath/IndiumCurl.framework/Versions/A/IndiumCurl
        mkdir -p "$framework/Versions/A/Resources"
    else
        binary="$framework/IndiumCurl" headers="$framework/Headers" modules="$framework/Modules" plist="$framework/Info.plist"
    fi
    mkdir -p "$headers" "$modules"
    cp "$SRC"/curl/include/curl/*.h "$headers/"
    printf 'framework module IndiumCurl {\n    umbrella header "curl.h"\n    textual header "typecheck-gcc.h"\n    textual header "stdcheaders.h"\n    export *\n}\n' > "$modules/module.modulemap"
    echo '_curl_*' > "$build/exports"
    local library
    library="$(find "$build/curl/lib" -name 'libcurl*.a' | head -1)"
    xcrun --sdk "$sdk" clang++ -target "$triple" -isysroot "$sysroot" -dynamiclib -install_name "$id" -o "$binary" \
        -Wl,-force_load,"$library" "$ssl" "$crypto" "$prefix"/lib/libnghttp2.a "$prefix"/lib/libzstd.a "$prefix"/lib/libbrotlidec.a "$prefix"/lib/libbrotlicommon.a \
        -Wl,-exported_symbols_list,"$build/exports" -Wl,-dead_strip -Wl,-x -lz -licucore -liconv -framework Security -framework CoreFoundation -framework SystemConfiguration
    [[ -z "$(nm -gU "$binary" | awk '{print $3}' | grep -v '^_curl_')" ]] || die "the framework shows more than curl's functions"
    local platform=MacOSX minimum="<key>LSMinimumSystemVersion</key><string>$MACOS_MIN</string>"
    [[ "$sdk" == iphoneos ]] && platform=iPhoneOS
    [[ "$sdk" == iphonesimulator ]] && platform=iPhoneSimulator
    [[ "$sdk" == macosx ]] || minimum="<key>MinimumOSVersion</key><string>$IOS_MIN</string>"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>IndiumCurl</string>
<key>CFBundleIdentifier</key><string>org.hujk.indium.curl</string>
<key>CFBundleName</key><string>IndiumCurl</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>$CURL_VERSION</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
$minimum
</dict></plist>
PLIST
    if [[ "$sdk" == macosx ]]; then
        ln -s A "$framework/Versions/Current"
        for item in IndiumCurl Headers Modules Resources; do ln -s "Versions/Current/$item" "$framework/$item"; done
    fi
    codesign --force --sign - "$framework" 2> /dev/null
    printf '%s: %s KB\n' "$name" "$(($(stat -f %z "$binary") / 1024))"
}

build macos macosx "arm64-apple-macos$MACOS_MIN" "-DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOS_MIN"
build ios iphoneos "arm64-apple-ios$IOS_MIN" -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN"
build simulator iphonesimulator "arm64-apple-ios$IOS_MIN-simulator" -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN"

rm -rf "${OUT:?}"
xcodebuild -create-xcframework -framework "$WORK/ios/IndiumCurl.framework" -framework "$WORK/simulator/IndiumCurl.framework" \
    -framework "$WORK/macos/IndiumCurl.framework" -output "$OUT" > /dev/null
echo "$CURRENT" > "$WORK/fingerprint"
log "Built $OUT"
