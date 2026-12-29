# Sourced by build-libtorrent.sh and Android/scripts/build-libtorrent.sh, and read in parts by LinuxApp/scripts/build-libtorrent.sh and
# Windows/scripts/build-torrent.sh: fetches libtorrent, Boost and OpenSSL into CACHE,
# unpacks them into SRC and changes what goes around the app. GATE is Packages/NativeGate; `log` and `die` are the script's.
# Sets LT_SRC, BOOST_ROOT and OPENSSL_SRC, and how the libraries are configured: OPENSSL_OPTIONS and COMMON_ARGS (BRIDGE is
# Packages/TorrentKit/Bridge).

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

sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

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
    [[ "$(grep -oF "$3" "$file" | wc -l)" -eq "$2" ]] || perl -0pi -e "$4" "$file"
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
# (Apple's part of the file, and Linux's and Android's.)
replace include/libtorrent/config.hpp 2 'TORRENT_HAS_SYMLINK 0 // Indium' 's/(#endif \/\/ __APPLE__\n\n#define TORRENT_HAS_SYMLINK) 1/$1 0 \/\/ Indium/;
    s/(#define TORRENT_HAS_PTHREAD_SET_NAME 1\n#define TORRENT_HAS_SYMLINK) 1(\n#define TORRENT_USE_MADVISE 1)/$1 0 \/\/ Indium$2/'
filter='s/(#include "libtorrent\/ip_filter.hpp"\n)/$1#include "indium_filter.hpp"\n/;'
replace src/torrent.cpp 5 'indium_blocks(*m_ip_filter' "$filter"'
    s/m_ip_filter->access\((host|a|adr)\.address\(\)\) & ip_filter::blocked/indium_blocks(*m_ip_filter, $1)/g;
    s/m_ip_filter->access\(p->remote\(\)\.address\(\)\) & ip_filter::blocked/indium_blocks(*m_ip_filter, p->remote(), p->local_endpoint())/g'
replace src/peer_list.cpp 1 'indium_blocks(filter' "$filter"' s/\(filter\.access\(\(\*i\)->address\(\)\) & ip_filter::blocked\) == 0/!indium_blocks(filter, (*i)->ip())/'
replace src/http_tracker_connection.cpp 1 'indium_blocks(*tracker_req' "$filter"' s/tracker_req\(\)\.filter->access\(i->address\(\)\) == ip_filter::blocked/indium_blocks(*tracker_req().filter, *i)/'
replace src/udp_tracker_connection.cpp 1 'indium_blocks(*tracker_req' "$filter"' s/tracker_req\(\)\.filter->access\(k->address\(\)\) == ip_filter::blocked/indium_blocks(*tracker_req().filter, *k)/'
LT_AT=""; . "$BRIDGE/indium_hurry.sh"
if [[ ! -f "$OPENSSL_SRC/.extracted-$OPENSSL_SHA256" ]]; then
    log "Extracting OpenSSL $OPENSSL_VERSION"
    rm -rf "$OPENSSL_SRC"
    tar -xzf "$CACHE/openssl-${OPENSSL_VERSION}.tar.gz" -C "$SRC"
    touch "$OPENSSL_SRC/.extracted-$OPENSSL_SHA256"
fi

# --- how they are configured ----------------------------------------------------------
# Static libcrypto + libssl only. The openssldir points nowhere on purpose: no openssl.cnf is
# ever loaded, and the trusted CAs come from SSL_CERT_FILE, which the bridge sets to the CA
# bundle TorrentKit ships (Sources/TorrentKit/Resources/cacert.pem).
OPENSSL_OPTIONS=(no-shared no-module no-engine no-legacy no-apps no-tests no-docs
                 no-autoload-config no-ui-console --openssldir=/nonexistent/openssl --libdir=lib)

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
