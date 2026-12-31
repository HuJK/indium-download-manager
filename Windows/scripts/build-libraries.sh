#!/usr/bin/env bash
# Makes every library of the Windows version from a checkout that has none: the DLLs in Packages/*/Binaries/windows-<cpu>, and libcurl on the
# build machine. Each script says what it wants; this one has the order, and looks first whether all is there. What is up to date is left as
# it is. After it: check.sh Desktop, screens.sh, on-windows.sh package.ps1.
#
#   build-libraries.sh [NAME...]    all, or only these (curl, torrent, ...), in this order
#
# Beside the checkout it wants what the scripts read from the environment: ZLIB_GIT, SQLITE_SRC, and, where they are elsewhere than usual,
# ISH_SRC, MESON, WEBVIEW2_NUPKG, CARGO_HOME, RUSTUP_TOOLCHAIN. INDIUM_CPU=arm64: for arm64 (cpu.sh).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; top="$(cd "$here/../.." && pwd)"
. "$here/cpu.sh"
cache="${MEDIA_CACHE:-$top/Vendor/.cache}"
missing=0
lacks() { printf '%s\n' "$*" >&2; missing=1; }
command -v "$tool-g++" > /dev/null || lacks "$tool-g++ is missing (brew install mingw-w64; for arm64 llvm-mingw, cpu.sh)"
for name in cmake ninja pkg-config perl; do command -v "$name" > /dev/null || lacks "$name is missing (brew install cmake ninja pkgconf)"; done
[ -x "$(brew --prefix llvm)/bin/llvm-dlltool" ] || lacks 'llvm-dlltool is missing (brew install llvm)'
# shellcheck disable=SC2086
${MESON:-meson} --version > /dev/null 2>&1 || lacks 'meson is missing (MESON)'
PATH="$HOME/.cargo/bin:$PATH" rustup target list --installed 2> /dev/null | grep -qx "$rust" || lacks "Rust has no library for this Windows (rustup target add $rust; or RUSTUP_TOOLCHAIN is another)"
[ -f "$shared/machines" ] || lacks "$shared/machines is missing: WINDOWS=user@address of the build machine"
[ -n "${ZLIB_GIT:-}" ] || lacks 'ZLIB_GIT: a clone of https://github.com/madler/zlib'
[ -f "${SQLITE_SRC:-/nowhere}/sqlite3.c" ] || lacks "SQLITE_SRC: a folder with SQLite's amalgamation, version $(sed -n 's/^sqlite=\([0-9.]*\) .*/\1/p' "$here/build-linux.sh") (Android/scripts/fetch-sources.sh)"
[ -f "${ISH_SRC:-$top/../ish-arm64}/deps/build-dynarmic.sh" ] || lacks "ISH_SRC: the checkout of the kernel's fork (default: ish-arm64 beside this one)"
# These two take the archives as they are; the others fetch what is not there.
value() { sed -n "s/^$1=//p" "$top/scripts/libtorrent-source.sh"; }
for archive in "libtorrent-rasterbar-$(value LT_VERSION).tar.gz" "boost-$(value BOOST_VERSION)-b2-nodocs.tar.xz" "openssl-$(value OPENSSL_VERSION).tar.gz"; do
    [ -f "$cache/$archive" ] || lacks "$cache/$archive is missing: its address is in scripts/libtorrent-source.sh"
done
while read -r _ archive _ url; do [ -f "$cache/$archive" ] || lacks "$cache/$archive is missing: $url"; done \
    < <(sed -n '/^SOURCES=(/,/^)/p' "$top/scripts/build-ffmpeg.sh" | sed -n 's/^ *"\(.*\)"$/\1/p')
[ "$missing" = 0 ] || exit 1

[ $# -gt 0 ] || set -- curl torrent devices ffmpeg tls linux wasm ed2k webview2
mkdir -p "$scratch/logs"
for name in curl torrent devices ffmpeg tls linux wasm ed2k webview2; do
    case " $* " in *" $name "*) ;; *) continue ;; esac
    script="$here/build-$name.sh"; [ "$name" != webview2 ] || script="$here/get-webview2.sh"
    printf '%s: ' "$name"; began=$SECONDS
    "$script" > "$scratch/logs/build-$name.txt" 2>&1 || { echo "failed, $scratch/logs/build-$name.txt"; tail -8 "$scratch/logs/build-$name.txt"; exit 1; }
    echo "$((SECONDS - began)) s"
done
