#!/usr/bin/env bash
# Builds libtorrent with OpenSSL and the C bridge (Packages/TorrentKit/Bridge) for Windows on the Mac, with mingw-w64 (cpu.sh):
# indiumtorrent.dll and .lib, in Packages/TorrentKit/Binaries/windows-<cpu>. The versions, the settings and the changes are
# those of scripts/libtorrent-source.sh; only what is asked of Windows is another (Packages/NativeGate/gate_windows.cpp).
#
#   Windows/scripts/build-torrent.sh [--force]
#
# TORRENT_CACHE is a folder with the sources (Vendor/.cache of a checkout that has built the Mac's).
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
. "$(dirname "$0")/cpu.sh"
work="$scratch/torrent"
cache="${TORRENT_CACHE:-$top/Vendor/.cache}"
bridge="$top/Packages/TorrentKit/Bridge"; gate="$top/Packages/NativeGate"; out="$top/Packages/TorrentKit/Binaries/$platform"
jobs="$(sysctl -n hw.ncpu)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
value() { sed -n "s/^$1=//p" "$top/scripts/libtorrent-source.sh"; }
for name in $tool-g++ cmake ninja perl; do command -v "$name" > /dev/null || die "$name is missing (brew install mingw-w64 cmake ninja; cpu.sh)"; done

mkdir -p "$work/src" "$out"
[ "${1:-}" != --force ] || rm -rf "$work/src" "$work/build" "$work/openssl"
unpack() { # name, version, archive, what of it
    local folder="$work/src/$1-$2" want; want="$(value "$4_SHA256")"
    [ -f "$folder/.checked-$want" ] && return
    [ "$(shasum -a 256 "$cache/$3" | cut -d' ' -f1)" = "$want" ] || die "$3 is not the one that was reviewed"
    rm -rf "$folder"
    tar -xf "$cache/$3" -C "$work/src" "$1-$2${5:-}"
    touch "$folder/.checked-$want"
}
unpack libtorrent-rasterbar "$(value LT_VERSION)" "libtorrent-rasterbar-$(value LT_VERSION).tar.gz" LT
unpack boost "$(value BOOST_VERSION)" "boost-$(value BOOST_VERSION)-b2-nodocs.tar.xz" BOOST /boost
unpack openssl "$(value OPENSSL_VERSION)" "openssl-$(value OPENSSL_VERSION).tar.gz" OPENSSL
lt="$work/src/libtorrent-rasterbar-$(value LT_VERSION)"; boost="$work/src/boost-$(value BOOST_VERSION)"; openssl="$work/src/openssl-$(value OPENSSL_VERSION)"

# What a library does by itself goes through the app: places are replaced here, and the build stops when they are not where
# they were.
replace() { # file, how many places, the new text to count, perl
    grep -qF "$3" "$1" || perl -0pi -e "$4" "$1"
    [ "$(grep -oF "$3" "$1" | wc -l | tr -d ' ')" -eq "$2" ] || die "$1 is not what it was: expected $2 of $3, found $(grep -oF "$3" "$1" | wc -l)"
}
ops="$boost/boost/asio/detail/impl/socket_ops.ipp"
replace "$ops" 1 '::indium_connect('     's/return ::connect\(s,/return ::indium_connect(s,/g'
replace "$ops" 1 '::indium_accept('      's/= ::accept\(s,/= ::indium_accept(s,/g'
replace "$ops" 2 '::indium_WSASendTo('   's/= ::WSASendTo\(s,/= ::indium_WSASendTo(s,/g'
replace "$ops" 2 '::indium_WSARecvFrom(' 's/= ::WSARecvFrom\(s,/= ::indium_WSARecvFrom(s,/g'
replace "$ops" 2 '::indium_getaddrinfo(' 's/= ::getaddrinfo\(host/= ::indium_getaddrinfo(host/g'
replace "$lt/src/file.cpp"            1 'indium_CreateFileW('      's/return CreateFileW\(/return indium_CreateFileW(/g'
replace "$lt/src/truncate.cpp"        1 'indium_CreateFileW('      's/= CreateFileW\(/= indium_CreateFileW(/g'
replace "$lt/src/copy_file.cpp"       2 'indium_CreateFileW('      's/= ::CreateFileW\(/= indium_CreateFileW(/g'
replace "$lt/src/copy_file.cpp"       1 'indium_CopyFileW('        's/\(CopyFileW\(/(indium_CopyFileW(/g'
replace "$lt/src/posix_part_file.cpp" 2 '::indium_wfopen('         's/::_wfopen\(/::indium_wfopen(/g'
replace "$lt/src/posix_storage.cpp"   2 '::indium_wfopen('         's/::_wfopen\(/::indium_wfopen(/g'
replace "$lt/src/torrent_info.cpp"    1 '::indium_wfopen('         's/::_wfopen\(/::indium_wfopen(/g'
replace "$lt/src/directory.cpp"       1 'indium_FindFirstFileW('   's/= FindFirstFileW\(/= indium_FindFirstFileW(/g'
replace "$lt/src/path.cpp"            1 '::indium_wrename'         's/::_wrename/::indium_wrename/g'
replace "$lt/src/path.cpp"            1 'indium_CreateDirectoryW(' 's/\(CreateDirectoryW\(/(indium_CreateDirectoryW(/g'
replace "$lt/src/path.cpp"            1 'indium_CreateHardLinkW('  's/= CreateHardLinkW\(/= indium_CreateHardLinkW(/g'
replace "$lt/src/path.cpp"            1 'indium_DeleteFileW('      's/\(DeleteFileW\(/(indium_DeleteFileW(/g'
replace "$lt/src/path.cpp"            1 'indium_RemoveDirectoryW(' 's/\(RemoveDirectoryW\(/(indium_RemoveDirectoryW(/g'
# The certificates are those the app gives, as on the Mac; here it would put the system's in their place.
replace "$lt/src/session_impl.cpp"    1 '#if 0 // the app gives them' 's/#if defined TORRENT_WINDOWS && defined TORRENT_USE_OPENSSL && !defined TORRENT_WINRT(\n\t\t\/\/ TODO: come up)/#if 0 \/\/ the app gives them$1/'
filter='s/(#include "libtorrent\/ip_filter.hpp"\n)/$1#include "indium_filter.hpp"\n/;'
replace "$lt/src/torrent.cpp" 5 'indium_blocks(*m_ip_filter' "$filter"'
    s/m_ip_filter->access\((host|a|adr)\.address\(\)\) & ip_filter::blocked/indium_blocks(*m_ip_filter, $1)/g;
    s/m_ip_filter->access\(p->remote\(\)\.address\(\)\) & ip_filter::blocked/indium_blocks(*m_ip_filter, p->remote(), p->local_endpoint())/g'
replace "$lt/src/peer_list.cpp" 1 'indium_blocks(filter' "$filter"' s/\(filter\.access\(\(\*i\)->address\(\)\) & ip_filter::blocked\) == 0/!indium_blocks(filter, (*i)->ip())/'
replace "$lt/src/http_tracker_connection.cpp" 1 'indium_blocks(*tracker_req' "$filter"' s/tracker_req\(\)\.filter->access\(i->address\(\)\) == ip_filter::blocked/indium_blocks(*tracker_req().filter, *i)/'
replace "$lt/src/udp_tracker_connection.cpp" 1 'indium_blocks(*tracker_req' "$filter"' s/tracker_req\(\)\.filter->access\(k->address\(\)\) == ip_filter::blocked/indium_blocks(*tracker_req().filter, *k)/'
LT_AT="$lt/"; . "$bridge/indium_hurry.sh"
# With files that are mapped (TorrentSettings.DiskIO.usual, only here) a piece is known to be right before its blocks are written, and what is read
# from the file meanwhile is zeros. The app is told of those that are written (ltb_torrent_file_ready), and the list is kept until all are.
replace "$lt/src/torrent.cpp" 1 'is_piece_flushed(i)) st->pieces' 's/(if \(m_picker->)have_piece(\(i\)\) st->pieces\.set_bit\(i\);)/$1is_piece_flushed$2/'
replace "$lt/src/torrent.cpp" 1 'is_seeding() && m_picker->get_download_queue_size() == 0' \
    's/(void torrent::maybe_done_flushing\(\)\n\t\{\n\t\tif \(!has_picker\(\)\) return;\n\n\t\tif \(m_picker->is_seeding\(\))\)/$1 && m_picker->get_download_queue_size() == 0)/'

# Windows gives a UDP socket room for 64 KB, some 44 packets of uTP. When the computer was busy for a moment, those after them were lost, and what was
# sent again, too: libtorrent ends the connection after the third time. (Not for TCP, whose room Windows sees to itself as long as nobody sets it.)
replace "$lt/src/session_impl.cpp" 1 'udp::socket::receive_buffer_size(1 << 20)' \
    's/(\t\tset_socket_buffer_size\(ret->udp_sock->sock, m_settings, err\);\n)/$1\t\terror_code indium_room;\n\t\tret->udp_sock->sock.set_option(udp::socket::receive_buffer_size(1 << 20), indium_room);\n/'

# OpenSSL: the options of the Mac's.
if [ ! -f "$work/openssl/openssl/lib/libssl.a" ]; then
    echo 'OpenSSL'
    ssl_target=(mingw64); [ "$cpu" = x64 ] || ssl_target=("--config=$top/Windows/scripts/openssl-mingw-arm64.conf" mingwarm64)
    rm -rf "$work/openssl"; mkdir -p "$work/openssl/build"
    (cd "$work/openssl/build" && perl "$openssl/Configure" "${ssl_target[@]}" "--cross-compile-prefix=$tool-" no-shared no-module no-engine no-legacy no-apps no-tests no-docs no-autoload-config no-ui-console no-filenames \
        --openssldir=/nonexistent/openssl --libdir=lib --prefix=/openssl && make -j "$jobs" build_libs && make install_dev "DESTDIR=$work/openssl") > "$work/openssl.log" 2>&1 || { tail -30 "$work/openssl.log"; die 'OpenSSL'; }
fi

ssl="$work/openssl/openssl"
[ -f "$work/build/build.ninja" ] || cmake -S "$bridge" -B "$work/build" -G Ninja -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=$arch \
    -DCMAKE_C_COMPILER=$tool-gcc -DCMAKE_CXX_COMPILER=$tool-g++ -DCMAKE_RC_COMPILER=$tool-windres -DCMAKE_CXX_STANDARD=17 -DCMAKE_CXX_STANDARD_REQUIRED=ON -DCMAKE_CXX_EXTENSIONS=OFF \
    -DCMAKE_POLICY_DEFAULT_CMP0167=OLD "-DLIBTORRENT_SOURCE_DIR=$lt" "-DGATE=$gate" "-DBOOST_ROOT=$boost" "-DBoost_INCLUDE_DIR=$boost" -DBoost_NO_BOOST_CMAKE=ON -DBoost_NO_SYSTEM_PATHS=ON \
    -DOPENSSL_USE_STATIC_LIBS=TRUE "-DOPENSSL_ROOT_DIR=$ssl" "-DOPENSSL_INCLUDE_DIR=$ssl/include" "-DOPENSSL_SSL_LIBRARY=$ssl/lib/libssl.a" "-DOPENSSL_CRYPTO_LIBRARY=$ssl/lib/libcrypto.a" \
    -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=ON -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=ON -DBUILD_SHARED_LIBS=OFF -Ddeprecated-functions=OFF -Dlogging=OFF -Di2p=OFF -Dmutable-torrents=OFF -Dencryption=ON \
    -Ddht=ON -Dextensions=ON -Dexceptions=ON -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF -Dpython-bindings=OFF \
    "-DCMAKE_CXX_FLAGS=-w -ffunction-sections -fdata-sections -ffile-prefix-map=$work/= -ffile-prefix-map=$top/= -D_WIN32_WINNT=0x0A00 -DBOOST_ASIO_DISABLE_IOCP -I$bridge -I$gate -include $gate/gate.h" > "$work/configure.log" 2>&1 \
    || { tail -30 "$work/configure.log"; rm -f "$work/build/build.ninja"; die 'cmake'; }
cmake --build "$work/build" --target ltbridge torrent-rasterbar -j "$jobs" > "$work/build.log" 2>&1 || { grep -E 'error|Error' "$work/build.log" | head -30; tail -5 "$work/build.log"; die 'libtorrent'; }
grep -q TORRENT_USE_OPENSSL "$work/build/build.ninja" || die 'libtorrent did not find OpenSSL'
# Nothing of libtorrent's reaches the system around the app. (Volumes are looked at, and what is there.)
around="$($tool-nm -A -u "$work/build/libtorrent/libtorrent-rasterbar.a" 2> /dev/null | grep -E ' (__imp_)?(_wfopen|fopen|_wrename|rename|CopyFileW|MoveFile\w*|CreateDirectoryW|CreateHardLinkW|CreateSymbolicLinkW|DeleteFileW|RemoveDirectoryW|FindFirstFileW|connect|accept|WSAConnect|WSASendTo|WSARecvFrom|sendto|recvfrom|getaddrinfo|GetAddrInfoW|gethostbyname)$' || true)"
[ -z "$around" ] || die "calls that do not go through the app:
$around"

{ echo 'LIBRARY indiumtorrent.dll'; echo EXPORTS; $tool-nm "$work/build/libltbridge.a" 2> /dev/null | sed -n 's/^[0-9a-f]* T \(ltb_[a-z0-9_]*\)$/    \1/p' | sort -u; } > "$work/indiumtorrent.def"
$tool-g++ -shared -static -s -Wl,--gc-sections -Wl,--exclude-all-symbols -o "$out/indiumtorrent.dll" "$work/indiumtorrent.def" -Wl,--whole-archive "$work/build/libltbridge.a" -Wl,--no-whole-archive \
    "$work/build/libtorrent/libtorrent-rasterbar.a" "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a" -liphlpapi -lws2_32 -lcrypt32 -lbcrypt -lntdll -ldbghelp -ladvapi32 -luser32
import_library "$work/indiumtorrent.def" "$out/indiumtorrent.lib" indiumtorrent.dll
leaks="$(strings "$out"/indiumtorrent.* | grep -F -e "$HOME" -e "$top" -e "$work" | sort -u || true)"
[ -z "$leaks" ] || die "paths of this computer are in it:
$leaks"
$tool-objdump -p "$out/indiumtorrent.dll" | grep 'DLL Name' | sort
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
