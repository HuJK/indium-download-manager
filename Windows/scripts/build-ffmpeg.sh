#!/usr/bin/env bash
# Builds the media core for Windows on the Mac, with mingw-w64 (cpu.sh): indiumffmpeg.dll and .lib, FFmpeg with its tools
# ffmpeg and ffprobe, made to run inside the app, in Packages/DMMedia/Binaries/windows-<cpu>. The same as ../../scripts/build-ffmpeg.sh
# makes for Apple's systems, from the same sources, with the same parts (its lists are read from there), except that H.264 is encoded
# by OpenH264, HEVC by Kvazaar, and AV1 decoded by dav1d, as on Linux. What is behind the Linux environment's /dev/video* is another
# library (../../Packages/DMMedia/build-platform.sh).
#
# FFmpeg's own reader for DASH is not in it: it wants libxml2, which Windows does not have. (The app has its own.)
#
#   MEDIA_CACHE   a folder with the archives (Vendor/.cache of a checkout that has built the Mac's); nothing is fetched
#   ZLIB          the sources of zlib (default: those build-curl.sh unpacked)
# The codecs that Apple's build does not have are in $work/codecs: CODECS_ONLY=1 WORK=... build-platform.sh windows-<cpu> (wants meson).
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
. "$(dirname "$0")/cpu.sh"
work="$scratch/media"; cache="${MEDIA_CACHE:-$top/Vendor/.cache}"; zlib="${ZLIB:-$shared/curl-src/zlib}"
apple="$top/scripts/build-ffmpeg.sh"; bridge="$top/Packages/DMMedia/Bridge"; gate="$top/Packages/NativeGate"; out="$top/Packages/DMMedia/Binaries/$platform"
src="$work/src"; prefix="$work/prefix"; codecs="$work/codecs"; jobs="$(sysctl -n hw.ncpu)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ -f "$codecs/prefix/lib/libopenh264.a" ] || die "the codecs are not in $codecs"
export PATH="$codecs/nasm:$PATH"

eval "$(sed -n '/^SOURCES=(/,/^)/p; /^list() /p; /^DEMUXERS=/,/^    volumedetect .*)"$/p' "$apple")"
without() { tr ',' '\n' <<< "$1" | grep -vE "($2)$" | paste -sd, -; }
apples='_videotoolbox|_at|_vt'
DEMUXERS="$(without "$DEMUXERS" '^dash')"
DECODERS="$(without "$DECODERS" "$apples" | sed 's/,av1,/,libdav1d,/')"
ENCODERS="$(without "$ENCODERS" "$apples"),libopenh264,libkvazaar"
FILTERS="$(without "$FILTERS" "$apples")"

mkdir -p "$src" "$out" "$prefix/lib/pkgconfig" "$prefix/include"
for source in "${SOURCES[@]}"; do
    read -r name archive sha _ <<< "$source"
    [ -f "$cache/$archive" ] || die "$archive is not in $cache"
    done_as="$sha"; [ "$name" != ffmpeg ] || done_as="$sha $(shasum -a 256 < "$bridge/change.py" | cut -c1-16)"
    [ "$(cat "$src/$name/.done" 2> /dev/null)" = "$done_as" ] && continue
    [ "$(shasum -a 256 "$cache/$archive" | cut -d' ' -f1)" = "$sha" ] || die "$archive is not the file it should be"
    rm -rf "${src:?}/$name"; mkdir -p "$src/$name"
    tar -xf "$cache/$archive" -C "$src/$name" --strip-components 1
    [ "$name" != ffmpeg ] || { python3 -I "$bridge/change.py" "$src/ffmpeg"; rm -rf "$work/ffmpeg" "$work/configure.done"; }
    echo "$done_as" > "$src/$name/.done"
done
fresh() { cmp -s "$1" "$2" || cp "$1" "$2"; }
fresh "$bridge/http.c" "$src/ffmpeg/libavformat/http.c"
fresh "$bridge/indium.c" "$src/ffmpeg/libavformat/indium.c"

flags="-ffile-prefix-map=$work/= -ffile-prefix-map=$shared/= -D_WIN32_WINNT=0x0A00 $aligned"
step() { # name, folder, command: once, unless it failed
    [ -f "$work/$1.done" ] && return
    mkdir -p "$2"
    (cd "$2" && eval "$3") > "$work/$1.log" 2>&1 || { grep -iE '\berror' "$work/$1.log" | head -20; tail -5 "$work/$1.log"; die "$1 failed: $work/$1.log"; }
    touch "$work/$1.done"
    echo "$1"
}
step zlib "$work/zlib" "$tool-gcc -O2 $flags -c '$zlib'/*.c && rm -f gz*.o && $tool-ar rcs '$prefix/lib/libz.a' *.o && cp '$zlib/zlib.h' '$zlib/zconf.h' '$prefix/include/'"
printf 'Name: zlib\nDescription: zlib\nVersion: 1.3\nLibs: -L%s/lib -lz\nCflags: -I%s/include\n' "$prefix" "$prefix" > "$prefix/lib/pkgconfig/zlib.pc"
# (Opus has no way to ask a Windows on arm64 about its processor. All of them have NEON.)
opus=''; [ "$cpu" = x64 ] || opus='-DOPUS_MAY_HAVE_NEON=OFF -DOPUS_PRESUME_NEON=ON' opus_flags='-DOPUS_ARM_MAY_HAVE_NEON -DOPUS_ARM_MAY_HAVE_NEON_INTR'
step opus "$work/opus" "cmake -S '$src/opus' -B . -GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=$arch -DCMAKE_C_COMPILER=$tool-gcc '-DCMAKE_INSTALL_PREFIX=$prefix' -DCMAKE_INSTALL_LIBDIR=lib \
    '-DCMAKE_C_FLAGS=$flags${opus_flags:+ $opus_flags}' $opus -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DBUILD_SHARED_LIBS=OFF -DOPUS_STACK_PROTECTOR=OFF -DOPUS_FORTIFY_SOURCE=OFF && ninja install"
step lame "$work/lame" "CFLAGS='-O2 $flags' '$src/lame/configure' --host=$tool '--prefix=$prefix' --disable-shared --enable-static --disable-frontend --disable-decoder --disable-dependency-tracking && make -j$jobs && make install"
vpx='x86_64-win64-gcc --as=nasm'; [ "$cpu" = x64 ] || vpx=arm64-win64-gcc
step vpx "$work/vpx" "CROSS=$tool- '$src/vpx/configure' --target=$vpx '--prefix=$prefix' '--extra-cflags=$flags' '--extra-cxxflags=$flags' \
    --enable-runtime-cpu-detect --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-shared --enable-static --enable-pic --disable-webm-io --disable-libyuv \
    --enable-vp8 --enable-vp9 --enable-vp9-highbitdepth && python3 -I '$bridge/unpath.py' vpx_config.c '$work/' '$shared/' && make -j$jobs && make install"
# -mcmodel=small: otherwise a variable of another file is reached through a pointer the linker keeps once for all copies of a tool.
step configure "$work/ffmpeg" "PKG_CONFIG_LIBDIR='$prefix/lib/pkgconfig:$codecs/prefix/lib/pkgconfig' '$src/ffmpeg/configure' --prefix='$prefix' --enable-cross-compile --cross-prefix=$tool- --target-os=mingw32 --arch=$arch --strip=true --host-cc=cc --pkg-config=pkg-config \
    --extra-cflags='$flags -mcmodel=small -I$prefix/include -I$bridge' --extra-ldflags='-L$prefix/lib' --extra-libs='-lm $cxx_library' --pkg-config-flags=--static \
    --disable-everything --disable-autodetect --disable-shared --enable-static --disable-doc --disable-debug --disable-ffplay --enable-indev=lavfi --enable-small \
    --enable-w32threads --enable-zlib --enable-libvpx --enable-libopus --enable-libmp3lame --enable-libdav1d --enable-libopenh264 --enable-libkvazaar \
    --enable-parsers --enable-bsfs --enable-demuxer='$DEMUXERS' --enable-muxer='$MUXERS' --enable-decoder='$DECODERS' --enable-encoder='$ENCODERS' \
    --enable-protocol='$PROTOCOLS' --enable-filter='$FILTERS' || { tail -40 ffbuild/config.log; false; }"
grep -q '^#define FFMPEG_LICENSE "LGPL' "$work/ffmpeg/config.h" || die "FFmpeg is not under the LGPL"
for kind in DEMUXER MUXER DECODER ENCODER FILTER; do
    names="${kind}S"
    for item in ${!names//,/ }; do grep -q "^#define CONFIG_$(tr a-z A-Z <<< "$item")_$kind 1" "$work/ffmpeg/config_components.h" || echo "    not in it: $item ($kind)"; done
done
python3 -I "$bridge/unpath.py" "$work/ffmpeg/config.h" "$scratch/" "$top/"
[ "$scratch" = "$shared" ] || python3 -I "$bridge/unpath.py" "$work/ffmpeg/config.h" "$shared/" "$top/"
# A tool would read the app's command line instead of the one it is given, and take what the app's console says to end.
console='^(#define HAVE_(COMMANDLINETOARGVW|SETCONSOLECTRLHANDLER|KBHIT|PEEKNAMEDPIPE)) 1'
! grep -qE "$console" "$work/ffmpeg/config.h" || sed -i '' -E "s/$console/\1 0/" "$work/ffmpeg/config.h"
# The programs are not linked: `true` stands in for the linker.
make -C "$work/ffmpeg" -j"$jobs" LD=true ffmpeg_g.exe ffprobe_g.exe > "$work/ffmpeg.log" 2>&1 || { grep -E '\berror|Error' "$work/ffmpeg.log" | head -20; die "ffmpeg failed: $work/ffmpeg.log"; }
echo ffmpeg
. "$(dirname "$0")/link-ffmpeg.sh"
