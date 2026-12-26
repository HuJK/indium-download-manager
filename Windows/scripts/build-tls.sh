#!/usr/bin/env bash
# Builds the encryption of the local proxy (Packages/DMSockets/Sources/CTLS) for Windows x64 on the Mac, with mingw-w64 (Homebrew):
# indiumtls.dll and .lib, in Packages/DMSockets/Binaries/windows-x64, with OpenSSL, zlib and Brotli's decoder inside.
#   build-torrent.sh and build-ffmpeg.sh have to have run (OpenSSL, zlib); BROTLI: its sources (default: those build-curl.sh unpacked)
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}"; work="$scratch/tls"; tool=x86_64-w64-mingw32
openssl="$scratch/torrent/openssl/openssl"; zlib="$scratch/media/prefix"; brotli="${BROTLI:-$scratch/curl-src/brotli}"
source="$top/Packages/DMSockets/Sources/CTLS"; out="$top/Packages/DMSockets/Binaries/windows-x64"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ -f "$openssl/lib/libssl.a" ] || die 'OpenSSL is not built (build-torrent.sh)'
[ -f "$zlib/lib/libz.a" ] || die 'zlib is not built (build-ffmpeg.sh)'
mkdir -p "$work/brotli" "$out"
flags=(-O2 -D_WIN32_WINNT=0x0A00 "-ffile-prefix-map=$scratch/=" "-ffile-prefix-map=$top/=" -ffunction-sections -fdata-sections -Wa,-muse-unaligned-vector-move)
(cd "$work/brotli" && $tool-gcc "${flags[@]}" "-I$brotli/c/include" -c "$brotli"/c/common/*.c "$brotli"/c/dec/*.c)
# (clang's words for what may be NULL)
for part in tls decode; do $tool-gcc -std=gnu17 -Wall -Wextra "${flags[@]}" -D_Nullable= -D_Nonnull= "-I$source/include" "-I$openssl/include" "-I$zlib/include" "-I$brotli/c/include" -c "$source/$part.c" -o "$work/$part.o"; done
names="$(grep -oE '\bindium_[a-z_]+\(' "$source/include/ctls.h" | tr -d '(' | sort -u)"
{ echo 'LIBRARY indiumtls.dll'; echo EXPORTS; for name in $names; do echo "    $name"; done; } > "$work/indiumtls.def"
$tool-gcc -shared -static -s -Wl,--gc-sections -Wl,--exclude-all-symbols -o "$out/indiumtls.dll" "$work/indiumtls.def" "$work/tls.o" "$work/decode.o" "$work"/brotli/*.o "$openssl/lib/libssl.a" "$openssl/lib/libcrypto.a" "$zlib/lib/libz.a" \
    -lws2_32 -lcrypt32 -lbcrypt -ladvapi32 -luser32
"${DLLTOOL:-$(brew --prefix llvm)/bin/llvm-dlltool}" -m i386:x86-64 -d "$work/indiumtls.def" -l "$out/indiumtls.lib" -D indiumtls.dll
leaks="$(strings "$out"/indiumtls.* | grep -F -e "$HOME" -e "$top" -e "$scratch" | sort -u | head -5 || true)"
[ -z "$leaks" ] || die "paths of this computer are in it:
$leaks"
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
