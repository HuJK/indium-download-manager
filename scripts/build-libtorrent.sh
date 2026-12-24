#!/usr/bin/env bash
# Builds OpenSSL, libtorrent-rasterbar and the C bridge (Packages/TorrentKit/Bridge) into
# Vendor/LibTorrent.xcframework with three static-library slices:
#   ios-arm64, ios-arm64-simulator, macos-arm64 (the last one is for `swift test`).
# Consumers only see the bridge header and module map (Swift module `CLibTorrent`).
#
# Sources come only from the official release locations and are checked against the
# sha256 pinned below; downloads are cached in Vendor/.cache/. Re-running is cheap:
# nothing is done when this script, the bridge sources and Xcode are unchanged since the
# last build, and CMake/Ninja only recompile what changed otherwise.
#
# Usage: scripts/build-libtorrent.sh [--force] [--clean] [--jobs N] [--with-x86_64-simulator]
#   --force                  rebuild the xcframework even if it looks up to date
#   --clean                  delete the intermediate build tree (Vendor/.build) first
#   --with-x86_64-simulator  make the simulator slice arm64+x86_64, for builds that target
#                            'generic/platform=iOS Simulator' without excluding x86_64
set -euo pipefail

# --- pinned sources -------------------------------------------------------------------
LT_VERSION=2.0.16
LT_SHA256=8463b8d786141c3923dbf54ab34e5c3312af9913b591239cb0e30f66ead34b9b
LT_URL="https://github.com/arvidn/libtorrent/releases/download/v${LT_VERSION}/libtorrent-rasterbar-${LT_VERSION}.tar.gz"

BOOST_VERSION=1.92.0
BOOST_SHA256=ea7b982002cc9dfbe59b0b217b206f470dc75f3de0bb2973d844118934d82411
BOOST_URL="https://github.com/boostorg/boost/releases/download/boost-${BOOST_VERSION}/boost-${BOOST_VERSION}-b2-nodocs.tar.xz"

# TLS for HTTPS trackers, HTTPS web seeds and SSL torrents. 3.5 is an LTS release (to 2030).
OPENSSL_VERSION=3.5.10
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"

IOS_MIN=17.0
MACOS_MIN=14.0

# --- paths ----------------------------------------------------------------------------
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/Vendor"
CACHE="$VENDOR/.cache"
WORK="$VENDOR/.build"
SRC="$WORK/src"
BRIDGE="$ROOT/Packages/TorrentKit/Bridge"
GATE="$ROOT/Packages/NativeGate"
OUT="$VENDOR/LibTorrent.xcframework"
STAMP="$WORK/xcframework.fingerprint"

FORCE=0
SIM_X86_64=0
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force) FORCE=1 ;;
        --clean) rm -rf "$WORK" ;;
        --jobs|-j) JOBS="$2"; shift ;;
        --with-x86_64-simulator) SIM_X86_64=1 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

log() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for tool in cmake ninja xcrun xcodebuild libtool shasum curl tar perl make; do
    command -v "$tool" >/dev/null || die "$tool is required (cmake and ninja: brew install cmake ninja)"
done

sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

# Everything that affects the output. If it matches the last build, there is nothing to do.
fingerprint() {
    {
        cat "${BASH_SOURCE[0]}"
        cat "$BRIDGE/CMakeLists.txt" "$BRIDGE/ltbridge.h" "$BRIDGE/ltbridge.cpp" "$BRIDGE/module.modulemap" "$BRIDGE/indium_filter.hpp" "$GATE"/gate.*
        xcodebuild -version 2>/dev/null
        echo "sim-x86_64=$SIM_X86_64"
    } | shasum -a 256 | awk '{print $1}'
}

CURRENT_FP="$(fingerprint)"
if [[ $FORCE -eq 0 && -d "$OUT" && -f "$STAMP" && "$(cat "$STAMP")" == "$CURRENT_FP" ]]; then
    echo "LibTorrent.xcframework is up to date ($OUT)"
    exit 0
fi

# --- fetch ----------------------------------------------------------------------------
fetch() { # url file sha256
    local url="$1" file="$CACHE/$2" want="$3"
    mkdir -p "$CACHE"
    if [[ -f "$file" ]]; then
        [[ "$(sha256 "$file")" == "$want" ]] && return 0
        echo "checksum mismatch for cached $2, downloading again"
        rm -f "$file"
    fi
    log "Downloading $2"
    curl -fL --retry 3 --proto '=https' --tlsv1.2 -o "$file.part" "$url"
    local got; got="$(sha256 "$file.part")"
    if [[ "$got" != "$want" ]]; then
        rm -f "$file.part"
        die "sha256 mismatch for $2: expected $want, got $got"
    fi
    mv "$file.part" "$file"
}

fetch "$LT_URL" "libtorrent-rasterbar-${LT_VERSION}.tar.gz" "$LT_SHA256"
fetch "$BOOST_URL" "boost-${BOOST_VERSION}-b2-nodocs.tar.xz" "$BOOST_SHA256"
fetch "$OPENSSL_URL" "openssl-${OPENSSL_VERSION}.tar.gz" "$OPENSSL_SHA256"

# --- extract --------------------------------------------------------------------------
LT_SRC="$SRC/libtorrent-rasterbar-${LT_VERSION}"
BOOST_ROOT="$SRC/boost-${BOOST_VERSION}"
OPENSSL_SRC="$SRC/openssl-${OPENSSL_VERSION}"
mkdir -p "$SRC"
if [[ ! -f "$LT_SRC/.extracted-$LT_SHA256" ]]; then
    log "Extracting libtorrent $LT_VERSION"
    rm -rf "$LT_SRC"
    tar -xzf "$CACHE/libtorrent-rasterbar-${LT_VERSION}.tar.gz" -C "$SRC"
    touch "$LT_SRC/.extracted-$LT_SHA256"
fi
if [[ ! -f "$BOOST_ROOT/.extracted-$BOOST_SHA256" ]]; then
    # libtorrent only needs Boost's headers (Asio, Multiprecision, ...): no Boost build.
    log "Extracting Boost $BOOST_VERSION headers"
    rm -rf "$BOOST_ROOT"
    tar -xJf "$CACHE/boost-${BOOST_VERSION}-b2-nodocs.tar.xz" -C "$SRC" "boost-${BOOST_VERSION}/boost"
    touch "$BOOST_ROOT/.extracted-$BOOST_SHA256"
fi
# What a library does by itself goes through the app: places are replaced here, and the build stops when they are not
# where they were (docs/architecture-next.md, rules for changing third-party libraries).
#
# Asio's socket calls ask the app's firewall first (Packages/NativeGate). The six system calls
# are the only ones Asio makes to connect, accept, send and receive. Its name lookups are asked for too.
SOCKET_OPS="$BOOST_ROOT/boost/asio/detail/impl/socket_ops.ipp"
if ! grep -q '::indium_connect(' "$SOCKET_OPS"; then
    log "Putting the firewall check into Asio's socket calls"
    perl -0pi -e '
        s/([ =])::(connect|accept|sendto|recvfrom)\(s,/$1::indium_$2(s,/g;
        s/([ =])::(sendmsg|recvmsg)\(s, &msg,/$1::indium_$2(s, &msg,/g;
    ' "$SOCKET_OPS"
fi
[[ "$(grep -cE '::indium_(connect|accept|sendto|recvfrom|sendmsg|recvmsg)\(' "$SOCKET_OPS")" == 9 ]] || die "Asio's socket calls are not where they were: check $SOCKET_OPS"
if grep -nE '[ =]::(connect|accept|sendto|recvfrom|sendmsg|recvmsg)\(' "$SOCKET_OPS"; then
    die "a socket call in Asio does not ask the firewall"
fi
# The sockets it makes, binds, listens with, sets up and closes, and its waiting for them, so that the ones iOS takes
# back while the app is suspended can be put back (Packages/NativeGate, gate.h).
if ! grep -q '::indium_socket(' "$SOCKET_OPS"; then
    perl -0pi -e '
        s/::socket\(af, type, protocol\)/::indium_socket(af, type, protocol)/g;
        s/::bind\(s, static_cast/::indium_bind(s, static_cast/;
        s/::listen\(s, backlog\)/::indium_listen(s, backlog)/;
        s/([ =(])::setsockopt\(/$1::indium_setsockopt(/g;
        s/([ =])::close\((new_)?s\)/$1::indium_close($2s)/g;
    ' "$SOCKET_OPS"
fi
for call in socket:2 bind:1 listen:1 setsockopt:4 close:4; do
    [[ "$(grep -cE "[ =(]::indium_${call%%:*}\(" "$SOCKET_OPS")" == "${call##*:}" ]] || die "Asio's ${call%%:*} calls are not where they were: check $SOCKET_OPS"
done
if grep -nE '[ =(]::(socket|bind|listen|setsockopt|close)\(' "$SOCKET_OPS"; then
    die "a socket call in Asio does not go through the gate"
fi
REACTOR="$BOOST_ROOT/boost/asio/detail/impl/kqueue_reactor.ipp"
if ! grep -q '::indium_kevent(' "$REACTOR"; then
    perl -0pi -e 's/::kevent\(kqueue_fd_,/::indium_kevent(kqueue_fd_,/g; s/= kevent\(kqueue_fd_, 0, 0, events, 128, timeout\)/= ::indium_kevent(kqueue_fd_, 0, 0, events, 128, timeout)/' "$REACTOR"
fi
# Closing the kqueue too, so the gate forgets what was registered in it.
perl -pi -e 's/^(\s*)close\(kqueue_fd_\);/$1::indium_close(kqueue_fd_);/' "$REACTOR"
[[ "$(grep -c '::indium_kevent(' "$REACTOR")" == 10 && "$(grep -c '::indium_close(kqueue_fd_)' "$REACTOR")" == 1 ]] \
    || die "Asio's kqueue calls are not where they were: check $REACTOR"
if grep -nE '(^|[^_])kevent\(kqueue_fd_' "$REACTOR" | grep -v indium_kevent; then
    die "Asio waits for its sockets without the gate"
fi

grep -q '= ::indium_getaddrinfo(' "$SOCKET_OPS" \
    || perl -pi -e 's/= ::getaddrinfo\(host, service, &hints, result\)/= ::indium_getaddrinfo(host, service, &hints, result)/' "$SOCKET_OPS"
[[ "$(grep -c '= ::indium_getaddrinfo(' "$SOCKET_OPS")" == 2 ]] || die "Asio's name lookups are not where they were: check $SOCKET_OPS"

# libtorrent's own file calls are held to the folders it was given (Packages/NativeGate), a torrent's peers,
# trackers and web seeds to its own rules (Bridge/indium_filter.hpp), and it makes no symbolic links: a torrent's
# may lead out of its own folder, because we rename what it is saved as.
replace() { # file, how many places, the new text to count, perl
    local file="$LT_SRC/$1"
    grep -qF "$3" "$file" || perl -0pi -e "$4" "$file"
    [[ "$(grep -oF "$3" "$file" | wc -l)" -eq "$2" ]] || die "libtorrent's $1 is not what it was: expected $2 of $3"
}
replace src/file.cpp            2 '::indium_open('    's/= ::open\(/= ::indium_open(/g'
replace src/truncate.cpp        1 '::indium_open('    's/= ::open\(/= ::indium_open(/g'
replace src/copy_file.cpp       2 '::indium_open('    's/= ::open\(/= ::indium_open(/g'
replace src/posix_part_file.cpp 2 '::indium_fopen('   's/\(::fopen\(/(::indium_fopen(/g'
replace src/posix_storage.cpp   2 '::indium_fopen('   's/= std::fopen\(/= ::indium_fopen(/g'
replace src/torrent_info.cpp    1 '::indium_fopen('   's/\(std::fopen\(/(::indium_fopen(/g'
replace src/directory.cpp       1 '::indium_opendir(' 's/= ::opendir\(/= ::indium_opendir(/g'
replace src/path.cpp            1 '::indium_rename'   's/#define RenameFunction_ ::rename\n/#define RenameFunction_ ::indium_rename\n/'
replace src/path.cpp            1 '::indium_mkdir('   's/= ::mkdir\(/= ::indium_mkdir(/g'
replace src/path.cpp            2 '::indium_link('    's/= ::link\(/= ::indium_link(/g;
    s/::linkat\(AT_FDCWD, n_exist\.c_str\(\), AT_FDCWD, n_link\.c_str\(\)\s*, AT_SYMLINK_FOLLOW\)/::indium_link(n_exist.c_str(), n_link.c_str())/'
replace src/path.cpp            1 '::indium_remove('  's/\(::remove\(f\.c_str\(\)\)/(::indium_remove(f.c_str())/g'
replace include/libtorrent/config.hpp 1 'TORRENT_HAS_SYMLINK 0 // Indium' 's/(#endif \/\/ __APPLE__\n\n#define TORRENT_HAS_SYMLINK) 1/$1 0 \/\/ Indium/'
filter='s/(#include "libtorrent\/ip_filter.hpp"\n)/$1#include "indium_filter.hpp"\n/;'
replace src/torrent.cpp 5 'indium_blocks(*m_ip_filter' "$filter"'
    s/m_ip_filter->access\((host|a|adr)\.address\(\)\) & ip_filter::blocked/indium_blocks(*m_ip_filter, $1)/g;
    s/m_ip_filter->access\(p->remote\(\)\.address\(\)\) & ip_filter::blocked/indium_blocks(*m_ip_filter, p->remote(), p->local_endpoint())/g'
replace src/peer_list.cpp 1 'indium_blocks(filter' "$filter"' s/\(filter\.access\(\(\*i\)->address\(\)\) & ip_filter::blocked\) == 0/!indium_blocks(filter, (*i)->ip())/'
replace src/http_tracker_connection.cpp 1 'indium_blocks(*tracker_req' "$filter"' s/tracker_req\(\)\.filter->access\(i->address\(\)\) == ip_filter::blocked/indium_blocks(*tracker_req().filter, *i)/'
replace src/udp_tracker_connection.cpp 1 'indium_blocks(*tracker_req' "$filter"' s/tracker_req\(\)\.filter->access\(k->address\(\)\) == ip_filter::blocked/indium_blocks(*tracker_req().filter, *k)/'
if [[ ! -f "$OPENSSL_SRC/.extracted-$OPENSSL_SHA256" ]]; then
    log "Extracting OpenSSL $OPENSSL_VERSION"
    rm -rf "$OPENSSL_SRC"
    tar -xzf "$CACHE/openssl-${OPENSSL_VERSION}.tar.gz" -C "$SRC"
    touch "$OPENSSL_SRC/.extracted-$OPENSSL_SHA256"
fi

# --- OpenSSL, one slice ---------------------------------------------------------------
# Static libcrypto + libssl only. The openssldir points nowhere on purpose: no openssl.cnf is
# ever loaded, and the trusted CAs come from SSL_CERT_FILE, which the bridge sets to the CA
# bundle TorrentKit ships (Sources/TorrentKit/Resources/cacert.pem).
OPENSSL_OPTIONS=(no-shared no-module no-engine no-legacy no-apps no-tests no-docs
                 no-autoload-config no-ui-console --openssldir=/nonexistent/openssl --libdir=lib)

build_openssl() { # name configure-target min-version-flag
    local name="$1" target="$2" min_flag="$3"
    local dir="$WORK/openssl-$name"
    local prefix="$dir/install"
    local args=("$target" "${OPENSSL_OPTIONS[@]}" "--prefix=$prefix" "$min_flag")
    local args_fp; args_fp="$(printf '%s\n' "$OPENSSL_SHA256" "${args[@]}" | shasum -a 256 | awk '{print $1}')"
    if [[ -f "$prefix/lib/libssl.a" && "$(cat "$dir/.args" 2>/dev/null)" == "$args_fp" ]]; then
        return 0
    fi
    log "Building OpenSSL for $name"
    rm -rf "$dir"
    mkdir -p "$dir/build"
    ( cd "$dir/build" && perl "$OPENSSL_SRC/Configure" "${args[@]}" ) > "$dir/configure.log" 2>&1 \
        || { tail -40 "$dir/configure.log"; die "OpenSSL configure failed for $name (see $dir/configure.log)"; }
    ( cd "$dir/build" && make -j "$JOBS" build_libs && make install_dev ) > "$dir/build.log" 2>&1 \
        || { tail -60 "$dir/build.log"; die "OpenSSL build failed for $name (see $dir/build.log)"; }
    [[ -f "$prefix/lib/libssl.a" && -f "$prefix/lib/libcrypto.a" ]] || die "missing OpenSSL libraries for $name"
    echo "$args_fp" > "$dir/.args"
}

# --- build one slice ------------------------------------------------------------------
# libtorrent options: static, no deprecated API, no logging/i2p (lean), OpenSSL (not GnuTLS)
# for TLS and hashing. Peer protocol encryption (MSE/PE) uses libtorrent's built-in RC4/DH.
COMMON_ARGS=(
    -G Ninja
    -DCMAKE_BUILD_TYPE=MinSizeRel
    -DCMAKE_CXX_STANDARD=17
    -DCMAKE_CXX_STANDARD_REQUIRED=ON
    -DCMAKE_CXX_EXTENSIONS=OFF
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
    -DCMAKE_POLICY_DEFAULT_CMP0167=OLD
    "-DLIBTORRENT_SOURCE_DIR=$LT_SRC"
    "-DGATE=$GATE"
    "-DBOOST_ROOT=$BOOST_ROOT"
    "-DBoost_INCLUDE_DIR=$BOOST_ROOT"
    -DBoost_NO_BOOST_CMAKE=ON
    -DBoost_NO_SYSTEM_PATHS=ON
    -DOPENSSL_USE_STATIC_LIBS=TRUE
    -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=ON
    -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=ON
    -DBUILD_SHARED_LIBS=OFF
    -Ddeprecated-functions=OFF
    -Dlogging=OFF
    -Di2p=OFF
    -Dmutable-torrents=OFF
    -Dencryption=ON
    -Ddht=ON
    -Dextensions=ON
    -Dexceptions=ON
    -Dbuild_tests=OFF
    -Dbuild_examples=OFF
    -Dbuild_tools=OFF
    -Dpython-bindings=OFF
    # -Wno-* keeps libtorrent's -Weverything quiet.
    "-DCMAKE_CXX_FLAGS=-Wno-deprecated-declarations -Wno-everything -I$BRIDGE -I$GATE -include $GATE/gate.h"
    "-DCMAKE_C_FLAGS=-Wno-everything"
)

build_slice() { # name system sysroot deployment-target openssl-target openssl-min-flag [arch]
    local name="$1" system="$2" sysroot="$3" min="$4" arch="${7:-arm64}"
    build_openssl "$name" "$5" "$6"
    local dir="$WORK/$name"
    local ssl="$WORK/openssl-$name/install"
    local args=("${COMMON_ARGS[@]}" "-DCMAKE_SYSTEM_NAME=$system" "-DCMAKE_OSX_SYSROOT=$sysroot"
                "-DCMAKE_OSX_ARCHITECTURES=$arch" "-DCMAKE_OSX_DEPLOYMENT_TARGET=$min"
                "-DOPENSSL_ROOT_DIR=$ssl" "-DOPENSSL_INCLUDE_DIR=$ssl/include"
                "-DOPENSSL_SSL_LIBRARY=$ssl/lib/libssl.a" "-DOPENSSL_CRYPTO_LIBRARY=$ssl/lib/libcrypto.a")
    # CMake keeps the SDK's path, which has its version in it: a new Xcode means configuring again.
    local args_fp; args_fp="$(printf '%s\n' "${args[@]}" "$(xcrun --sdk "$sysroot" --show-sdk-path)" \
        | shasum -a 256 | awk '{print $1}')"
    if [[ ! -f "$dir/build.ninja" || "$(cat "$dir/.args" 2>/dev/null)" != "$args_fp" ]]; then
        log "Configuring $name"
        rm -rf "$dir"
        mkdir -p "$dir"
        cmake -S "$BRIDGE" -B "$dir" "${args[@]}" > "$dir/configure.log" 2>&1 \
            || { tail -40 "$dir/configure.log"; die "configure failed for $name (see $dir/configure.log)"; }
        echo "$args_fp" > "$dir/.args"
    fi
    log "Building $name"
    cmake --build "$dir" --target ltbridge torrent-rasterbar -j "$JOBS" > "$dir/build.log" 2>&1 \
        || { tail -60 "$dir/build.log"; die "build failed for $name (see $dir/build.log)"; }
    local lt_lib="$dir/libtorrent/libtorrent-rasterbar.a" bridge_lib="$dir/libltbridge.a"
    [[ -f "$lt_lib" && -f "$bridge_lib" ]] || die "missing build products for $name"
    grep -q "TORRENT_USE_OPENSSL" "$dir/build.ninja" || die "libtorrent did not pick up OpenSSL for $name"
    # Nothing of libtorrent's reaches the system around the app. (Reading /dev/urandom is all that is left.)
    local around; around="$(nm -A -u "$lt_lib" 2>/dev/null | grep -E ' _(open|openat|fopen|opendir|mkdir|rename|link|linkat|symlink|unlink|remove|connect|accept|sendto|sendmsg|recvfrom|recvmsg|getaddrinfo|gethostbyname)$' || true)"
    [[ -z "$around" ]] || die "calls that do not go through the app:"$'\n'"$around"
    libtool -static -no_warning_for_no_symbols -o "$dir/libLibTorrent.a" \
        "$lt_lib" "$bridge_lib" "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a"
}

build_slice ios-arm64 iOS iphoneos "$IOS_MIN" ios64-xcrun "-mios-version-min=$IOS_MIN"
build_slice ios-arm64-simulator iOS iphonesimulator "$IOS_MIN" iossimulator-arm64-xcrun "-mios-simulator-version-min=$IOS_MIN"
build_slice macos-arm64 Darwin macosx "$MACOS_MIN" darwin64-arm64 "-mmacosx-version-min=$MACOS_MIN"
SIM_LIB="$WORK/ios-arm64-simulator/libLibTorrent.a"
if [[ $SIM_X86_64 -eq 1 ]]; then
    build_slice ios-x86_64-simulator iOS iphonesimulator "$IOS_MIN" iossimulator-x86_64-xcrun \
        "-mios-simulator-version-min=$IOS_MIN" x86_64
    mkdir -p "$WORK/ios-simulator-universal"
    SIM_LIB="$WORK/ios-simulator-universal/libLibTorrent.a"
    lipo -create "$WORK/ios-arm64-simulator/libLibTorrent.a" "$WORK/ios-x86_64-simulator/libLibTorrent.a" \
        -output "$SIM_LIB"
fi

# --- xcframework ----------------------------------------------------------------------
log "Creating LibTorrent.xcframework"
HEADERS="$WORK/headers"
rm -rf "$HEADERS"
# Headers live in a CLibTorrent/ subfolder so the module map cannot clash with other
# xcframeworks' module maps when Xcode copies headers into one include directory.
mkdir -p "$HEADERS/CLibTorrent"
cp "$BRIDGE/ltbridge.h" "$BRIDGE/module.modulemap" "$HEADERS/CLibTorrent/"

TMP_OUT="$WORK/out/LibTorrent.xcframework"
rm -rf "$TMP_OUT" && mkdir -p "$(dirname "$TMP_OUT")"
xcodebuild -create-xcframework \
    -library "$WORK/ios-arm64/libLibTorrent.a" -headers "$HEADERS" \
    -library "$SIM_LIB" -headers "$HEADERS" \
    -library "$WORK/macos-arm64/libLibTorrent.a" -headers "$HEADERS" \
    -output "$TMP_OUT" >/dev/null
rm -rf "$OUT"
mv "$TMP_OUT" "$OUT"
echo "$CURRENT_FP" > "$STAMP"

log "Done: $OUT ($(du -sh "$OUT" | awk '{print $1}'))"
