#!/usr/bin/env bash
# On the Linux build machine: builds the media core, libindiumffmpeg.so: FFmpeg with its tools ffmpeg and ffprobe, made to run inside
# the app. The same as ../../scripts/build-ffmpeg.sh makes for Apple's systems, from the same sources, with the same parts (its lists
# are read from there), except that H.264 is encoded by OpenH264, HEVC by Kvazaar, and AV1 decoded by dav1d: there is no system that has
# them. What is behind the Linux environment's /dev/video* is another library (../../Packages/DMMedia/build-platform.sh).
#
# The archives have to be in $INDIUM_HOME/downloads; nothing is fetched. The result: $INDIUM_HOME/media/lib.
# Usage: build-ffmpeg.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"

APPLE="$INDIUM_ROOT/scripts/build-ffmpeg.sh" MEDIA="$INDIUM_ROOT/Packages/DMMedia" GATE="$INDIUM_ROOT/Packages/NativeGate"
BRIDGE="$MEDIA/Bridge" CACHE="$INDIUM_HOME/downloads" WORK="$INDIUM_HOME/build/ffmpeg" OUT="$INDIUM_HOME/media/lib" JOBS="$(nproc)"
SRC="$WORK/src" prefix="$WORK/prefix" XML="$INDIUM_HOME/build/xml/prefix" cpu="$(uname -m)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
case "$cpu" in x86_64) platform=linux-x64 vpx=x86_64-linux-gcc ;; aarch64) platform=linux-arm64 vpx=arm64-linux-gcc ;; *) die "not for $cpu" ;; esac

[[ -f "$XML/lib/libxml2.a" ]] || die "libxml2 is not built (build-xml.sh)"
CURRENT="$({ cat "${BASH_SOURCE[0]}" "$OUT/xml.fingerprint" "$APPLE" "$MEDIA/build-platform.sh" "$BRIDGE"/*.{c,cpp,h,py} "$GATE"/gate*; gcc --version; } | sha256sum | cut -d' ' -f1)"
[[ "${1:-}" != --force && "$(cat "$OUT/fingerprint" 2> /dev/null)" == "$CURRENT" ]] && { echo "libindiumffmpeg.so is up to date"; exit; }

# Which archives, and what is in it: as for Apple's systems.
eval "$(sed -n '/^SOURCES=(/,/^)/p; /^list() /p; /^DEMUXERS=/,/^    volumedetect .*)"$/p' "$APPLE")"
without() { tr ',' '\n' <<< "$1" | grep -vE '(_videotoolbox|_at|_vt)$' | paste -sd, -; }
DECODERS="$(without "$DECODERS" | sed 's/,av1,/,libdav1d,/')"
ENCODERS="$(without "$ENCODERS"),libopenh264,libkvazaar"
FILTERS="$(without "$FILTERS")"

mkdir -p "$SRC" "$OUT" "$prefix/lib/pkgconfig"
for source in "${SOURCES[@]}"; do
    read -r name archive sha _ <<< "$source"
    [[ -f "$CACHE/$archive" ]] || die "$archive is not in $CACHE"
    # What is changed in FFmpeg belongs to its sources.
    [[ "$name" != ffmpeg ]] || sha="$sha $(sha256sum < "$BRIDGE/change.py" | cut -c1-16)"
    [[ "$(cat "$SRC/$name/.done" 2> /dev/null)" == "$sha" ]] && continue
    echo "${sha%% *}  $CACHE/$archive" | sha256sum -c --quiet - || die "$archive is not the file it should be"
    rm -rf "${SRC:?}/$name"
    mkdir -p "$SRC/$name"
    tar -xf "$CACHE/$archive" -C "$SRC/$name" --strip-components 1
    [[ "$name" != ffmpeg ]] || python3 -I "$BRIDGE/change.py" "$SRC/ffmpeg"
    [[ "$name" != ffmpeg ]] || rm -rf "$WORK/ffmpeg" "$WORK/configure.done"
    echo "$sha" > "$SRC/$name/.done"
done
fresh() { cmp -s "$1" "$2" || cp "$1" "$2"; }
fresh "$BRIDGE/http.c" "$SRC/ffmpeg/libavformat/http.c"
fresh "$BRIDGE/indium.c" "$SRC/ffmpeg/libavformat/indium.c"

# Not one of these may be left: each has a function of ours in its place.
BANNED='open|open64|openat|openat64|fopen|fopen64|freopen|freopen64|creat|creat64|opendir|mkdir|rename|renameat|renameat2|link|linkat|symlink|unlink|unlinkat|rmdir|remove|mkstemp|mkstemp64|mkostemp|mkostemp64|tmpfile|tmpfile64|connect|accept|accept4|sendto|sendmsg|sendmmsg|recvfrom|recvmsg|recvmmsg|getaddrinfo|gethostbyname|fork|vfork|posix_spawn|posix_spawnp|execve|execvp|execl|execlp|system|popen|exit|signal|sigaction|pthread_create|__open_2|__open64_2|__openat_2|__fopen_chk'

# Fortified functions have other names.
flags="-ffile-prefix-map=$WORK/= -U_FORTIFY_SOURCE -fPIC"
step() { # name, folder, command: once, unless it failed
    [[ -f "$WORK/$1.done" ]] && return
    mkdir -p "$2"
    (cd "$2" && eval "$3") > "$WORK/$1.log" 2>&1 || { grep -iE '\berror' "$WORK/$1.log" | head -20; tail -5 "$WORK/$1.log"; die "$1 failed: $WORK/$1.log"; }
    touch "$WORK/$1.done"
    log "$1"
}
# Those that nobody needs to wait for each other.
step codecs "$WORK/codecs" "CODECS_ONLY=1 CACHE='$CACHE' WORK='$WORK/codecs' CC=gcc CXX=g++ '$MEDIA/build-platform.sh' $platform" & codecs=$!
step opus "$WORK/opus" "cmake -S '$SRC/opus' -B . -GNinja -DCMAKE_BUILD_TYPE=Release '-DCMAKE_INSTALL_PREFIX=$prefix' -DCMAKE_INSTALL_LIBDIR=lib '-DCMAKE_C_FLAGS=$flags' -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DBUILD_SHARED_LIBS=OFF && ninja install" & opus=$!
step lame "$WORK/lame" "CFLAGS='-O2 $flags' '$SRC/lame/configure' '--prefix=$prefix' --disable-shared --enable-static --disable-frontend --disable-decoder --disable-dependency-tracking && make -j$JOBS && make install" & lame=$!
wait "$codecs"; wait "$opus"; wait "$lame"
[[ "$cpu" != x86_64 ]] || PATH="$WORK/codecs/nasm:$PATH"
step vpx "$WORK/vpx" "'$SRC/vpx/configure' --target=$vpx '--prefix=$prefix' '--extra-cflags=$flags' '--extra-cxxflags=$flags' \
    --enable-runtime-cpu-detect --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-shared --enable-static --enable-pic --disable-webm-io --disable-libyuv \
    --enable-vp8 --enable-vp9 --enable-vp9-highbitdepth && python3 -I '$BRIDGE/unpath.py' vpx_config.c '$INDIUM_HOME/' '$SWIFT_HOME' && make -j$JOBS && make install"
step configure "$WORK/ffmpeg" "PKG_CONFIG_LIBDIR='$prefix/lib/pkgconfig:$WORK/codecs/prefix/lib/pkgconfig:$XML/lib/pkgconfig:$(pkg-config --variable pc_path pkg-config)' '$SRC/ffmpeg/configure' --prefix='$prefix' --target-os=linux --arch=$cpu --strip=true \
    --extra-cflags='$flags -I$prefix/include -I$XML/include -I$BRIDGE' --extra-ldflags='-L$prefix/lib' --extra-libs='-lm -lstdc++' --pkg-config-flags=--static \
    --disable-everything --disable-autodetect --disable-shared --enable-static --enable-pic --disable-doc --disable-debug --disable-ffplay --enable-indev=lavfi --enable-small \
    --enable-pthreads --enable-zlib --enable-iconv --enable-libxml2 --enable-libvpx --enable-libopus --enable-libmp3lame --enable-libdav1d --enable-libopenh264 --enable-libkvazaar \
    --enable-parsers --enable-bsfs --enable-demuxer='$DEMUXERS' --enable-muxer='$MUXERS' --enable-decoder='$DECODERS' --enable-encoder='$ENCODERS' \
    --enable-protocol='$PROTOCOLS' --enable-filter='$FILTERS' || { tail -40 ffbuild/config.log; false; }"
grep -q '^#define FFMPEG_LICENSE "LGPL' "$WORK/ffmpeg/config.h" || die "FFmpeg is not under the LGPL"
for kind in DEMUXER MUXER DECODER ENCODER FILTER; do
    names="${kind}S"
    for item in ${!names//,/ }; do grep -q "^#define CONFIG_${item^^}_$kind 1" "$WORK/ffmpeg/config_components.h" || echo "    not in it: $item ($kind)"; done
done
python3 -I "$BRIDGE/unpath.py" "$WORK/ffmpeg/config.h" "$INDIUM_HOME/" "$SWIFT_HOME"
# The programs are not linked: `true` stands in for the linker.
make -C "$WORK/ffmpeg" -j"$JOBS" LD=true ffmpeg_g ffprobe_g > "$WORK/ffmpeg.log" 2>&1 || { grep -E '\berror|Error' "$WORK/ffmpeg.log" | head -20; die "ffmpeg failed: $WORK/ffmpeg.log"; }
log ffmpeg

copies=()
mapfile -t shared < <(find "$WORK/ffmpeg/fftools" -name '*.o' ! -name 'ff*.o' ! -path '*/graph/*' ! -path '*/resources/*' ! -name '*queue.o')
mapfile -t own < <(find "$WORK/ffmpeg/fftools" -name '*.o' ! -name 'ffprobe.o' \( -name 'ff*.o' -o -path '*/graph/*' -o -path '*/resources/*' -o -name '*queue.o' \))
# Two of ffmpeg, so that a quick job need not wait for a long one.
for copy in ffmpeg1 ffmpeg2 ffprobe; do
    objects=("${own[@]}")
    [[ "$copy" == ffprobe ]] && objects=("$WORK/ffmpeg/fftools/ffprobe.o")
    ld -r -o "$WORK/$copy.o" "${objects[@]}" "${shared[@]}"
    # Its names become its own, and its variables get memory of their own (runs.cpp).
    renamed=(--rename-section ".bss=tool_${copy}_bss")
    for part in .data .data.rel .data.rel.local; do renamed+=(--rename-section "$part=tool_${copy}_data"); done
    objcopy --keep-global-symbol=nobodys "${renamed[@]}" "$WORK/$copy.o"
    # Whatever else can be written would stay as the run before left it.
    written="$(readelf -SW "$WORK/$copy.o" | sed 's/^ *\[ *[0-9]*\] *//' | awk '$7 ~ /W/ && $5 !~ /^0+$/ && $1 !~ /^(tool_.*|\.data\.rel\.ro.*|\.init_array.*)$/ {print $1}' | sort -u)"
    [[ -z "$written" ]] || die "$copy has variables in $(echo $written)"
    copies+=("$WORK/$copy.o")
done
for source in mediagate runs; do
    # shellcheck disable=SC2086
    g++ $flags -std=c++17 -Os -Wno-attributes -I"$SRC/ffmpeg" -I"$WORK/ffmpeg" -c "$BRIDGE/$source.cpp" -o "$WORK/$source.o"
done
# Kvazaar ends the program where something cannot be; here that is the run's end (runs.cpp), not the app's.
objcopy --redefine-sym exit=indium_media_exit "$WORK/codecs/prefix/lib/libkvazaar.a" "$WORK/libkvazaar.a"
# The devices are the other library's.
printf '{ global: indium_media_run; indium_media_stop; indium_media_resume; local: *; };\n' > "$WORK/exports"
g++ -shared -o "$WORK/libindiumffmpeg.so" -Wl,-soname,libindiumffmpeg.so -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections -Wl,-z,nostart-stop-gc -Wl,-z,start-stop-visibility=hidden -Wl,--version-script="$WORK/exports" -static-libstdc++ -static-libgcc \
    "$WORK/mediagate.o" "$WORK/runs.o" "${copies[@]}" "$WORK"/ffmpeg/libav{device,filter,format,codec}/*.a "$WORK"/ffmpeg/libsw{scale,resample}/*.a "$WORK"/ffmpeg/libavutil/libavutil.a \
    "$prefix"/lib/lib{vpx,opus,mp3lame}.a "$WORK"/codecs/prefix/lib/lib{dav1d,openh264}.a "$WORK/libkvazaar.a" "$XML/lib/libxml2.a" -lz -lm
left="$(nm -D --undefined-only --format=just-symbols "$WORK/libindiumffmpeg.so" | grep -xE "($BANNED)(@.*)?" || true)"
[[ -z "$left" ]] || die "calls that do not go through the app: $(echo $left)"
strip --strip-unneeded -o "$OUT/libindiumffmpeg.so" "$WORK/libindiumffmpeg.so"
echo "$CURRENT" > "$OUT/fingerprint"
log "$OUT/libindiumffmpeg.so: $(($(stat -c %s "$OUT/libindiumffmpeg.so") / 1024)) KB, needs $(objdump -p "$OUT/libindiumffmpeg.so" | awk '/NEEDED/ {print $2}' | tr '\n' ' ')"
