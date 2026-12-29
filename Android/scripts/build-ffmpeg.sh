#!/usr/bin/env bash
# Builds the media core for Android on the Linux build machine: libindiumffmpeg.so, FFmpeg with its tools ffmpeg and ffprobe,
# made to run inside the app. The same as ../../scripts/build-ffmpeg.sh makes for Apple's systems, from the same sources, with
# the same parts (its lists are read from there), except that the system's own coders are MediaCodec's. What is behind the
# Linux environment's /dev/video* is another library (../../Packages/DMMedia/build-platform.sh).
#
# The archives have to be in $INDIUM_HOME/downloads/media; nothing is fetched. The result: $INDIUM_HOME/media/<abi>/lib.
# Usage: build-ffmpeg.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"

APPLE="$INDIUM_ROOT/scripts/build-ffmpeg.sh" BRIDGE="$INDIUM_ROOT/Packages/DMMedia/Bridge" GATE="$INDIUM_ROOT/Packages/NativeGate"
CACHE="$INDIUM_HOME/downloads/media" WORK="$INDIUM_HOME/build/ffmpeg" OUT="$INDIUM_HOME/media"
SRC="$WORK/src" BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin" API="${ANDROID_MIN:-29}" JOBS="$(nproc)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
force=0
[[ "${1:-}" != --force ]] || force=1

CURRENT="$({ cat "${BASH_SOURCE[0]}" "$APPLE" "$BRIDGE"/*.{c,cpp,h,py} "$GATE"/gate*; echo "$NDK_VERSION $API"; } | sha256sum | cut -d' ' -f1)"

# Which archives, and what is in it: as for Apple's systems.
eval "$(sed -n '/^SOURCES=(/,/^)/p; /^list() /p; /^DEMUXERS=/,/^    volumedetect .*)"$/p' "$APPLE")"
without() { tr ',' '\n' <<< "$1" | grep -vE '(_videotoolbox|_at|_vt)$' | paste -sd, -; }
# FFmpeg's own for AV1 is nothing without the system's part, so that one is the system's.
DECODERS="$(without "$DECODERS" | sed 's/,av1,/,/'),av1_mediacodec"
ENCODERS="$(without "$ENCODERS"),h264_mediacodec,hevc_mediacodec"
FILTERS="$(without "$FILTERS")"

mkdir -p "$SRC" "$OUT"
for source in "${SOURCES[@]}"; do
    read -r name archive sha _ <<< "$source"
    [[ -f "$CACHE/$archive" ]] || die "$archive is not in $CACHE"
    # What is changed in it belongs to it.
    mark="$sha"
    [[ "$name" != ffmpeg ]] || mark="$sha $(sha256sum < "$BRIDGE/change.py" | cut -c1-16)"
    [[ "$(cat "$SRC/$name/.done" 2> /dev/null)" == "$mark" ]] && continue
    echo "$sha  $CACHE/$archive" | sha256sum -c --quiet - || die "$archive is not the file it should be"
    rm -rf "${SRC:?}/$name"
    mkdir -p "$SRC/$name"
    tar -xf "$CACHE/$archive" -C "$SRC/$name" --strip-components 1
    [[ "$name" != ffmpeg ]] || { python3 -I "$BRIDGE/change.py" "$SRC/ffmpeg"; rm -rf "$WORK/arm64-v8a/ffmpeg" "$WORK/arm64-v8a/configure.done"; }
    echo "$mark" > "$SRC/$name/.done"
done
fresh() { cmp -s "$1" "$2" || cp "$1" "$2"; }
fresh "$BRIDGE/http.c" "$SRC/ffmpeg/libavformat/http.c"
fresh "$BRIDGE/indium.c" "$SRC/ffmpeg/libavformat/indium.c"

# Not one of these may be left: each has a function of ours in its place.
BANNED='open|open64|openat|fopen|fopen64|opendir|mkdir|rename|renameat|link|linkat|symlink|unlink|unlinkat|rmdir|mkstemp|mkostemp|connect|accept|accept4|sendto|sendmsg|sendmmsg|recvfrom|recvmsg|recvmmsg|getaddrinfo|gethostbyname|fork|vfork|posix_spawn|posix_spawnp|execve|execvp|system|popen|exit|signal|sigaction|pthread_create|__open_2|__openat_2'

build() { # abi, cpu, target, FFmpeg's name of the cpu, libvpx's target
    local abi="$1" cpu="$2" target="$3" arch="$4" vpx="$5"
    local build="$WORK/$abi" prefix="$WORK/$abi/prefix" cc="$BIN/$3$API-clang" cxx="$BIN/$3$API-clang++" map="-ffile-prefix-map=$WORK/="
    # Fortified functions have other names.
    local flags="$map -U_FORTIFY_SOURCE -fPIC"
    local xml="$SWIFT_SDKS/swift-$SWIFT_VERSION-RELEASE_android.artifactbundle/swift-android/swift-resources/usr/lib/swift_static-$cpu/android"
    mkdir -p "$prefix/lib/pkgconfig"
    step() { # name, folder, command: once, unless it failed
        [[ -f "$build/$1.done" ]] && return
        log "$abi: $1"
        mkdir -p "$2"
        (cd "$2" && eval "$3") > "$build/$1.log" 2>&1 || { grep -iE '\berror' "$build/$1.log" | head -20; tail -5 "$build/$1.log"; die "$1 failed for $abi: $build/$1.log"; }
        touch "$build/$1.done"
    }
    local tools="AR='$BIN/llvm-ar' NM='$BIN/llvm-nm' RANLIB='$BIN/llvm-ranlib' STRIP=true"
    step opus "$build/opus" "cmake -S '$SRC/opus' -B . -GNinja -DCMAKE_BUILD_TYPE=Release '-DCMAKE_TOOLCHAIN_FILE=$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake' -DANDROID_ABI=$abi -DANDROID_PLATFORM=android-$API \
        '-DCMAKE_INSTALL_PREFIX=$prefix' -DCMAKE_INSTALL_LIBDIR=lib '-DCMAKE_C_FLAGS=$flags' -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DBUILD_SHARED_LIBS=OFF && ninja install"
    step lame "$build/lame" "CC='$cc' $tools CFLAGS='-O2 $flags' '$SRC/lame/configure' --host=$target '--prefix=$prefix' --disable-shared --enable-static --disable-frontend --disable-decoder --disable-dependency-tracking && make -j$JOBS && make install"
    step vpx "$build/vpx" "CC='$cc' CXX='$cxx' LD='$cc' $tools AS='$cc -c' '$SRC/vpx/configure' --target=$vpx '--prefix=$prefix' '--extra-cflags=$flags' '--extra-cxxflags=$flags' \
        --enable-runtime-cpu-detect --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-shared --enable-static --enable-pic --disable-webm-io --disable-libyuv \
        --enable-vp8 --enable-vp9 --enable-vp9-highbitdepth && python3 -I '$BRIDGE/unpath.py' vpx_config.c '$INDIUM_HOME/' '$ANDROID_NDK_HOME' && make -j$JOBS && make install"
    # Swift's Foundation brings it along, without its headers. They are the machine's, alone: beside them are glibc's.
    mkdir -p "$prefix/include/libxml2"
    cp -r "$LIBXML_INCLUDE/libxml" "$prefix/include/libxml2/"
    # Swift's was made without ICU, the machine's with it.
    perl -0pi -e 's/#if 1(\s+#define LIBXML_ICU_ENABLED)/#if 0$1/' "$prefix/include/libxml2/libxml/xmlversion.h"
    printf 'Name: libxml\nDescription: libxml2\nVersion: 2.11\nLibs: %s/libxml2.a -lz -lm\nCflags: -I%s/include/libxml2\n' "$xml" "$prefix" > "$prefix/lib/pkgconfig/libxml-2.0.pc"
    step configure "$build/ffmpeg" "PKG_CONFIG_LIBDIR='$prefix/lib/pkgconfig' '$SRC/ffmpeg/configure' --prefix='$prefix' --enable-cross-compile --target-os=android --arch=$arch --cc='$cc' --cxx='$cxx' --ld='$cc' --ar='$BIN/llvm-ar' --nm='$BIN/llvm-nm' --ranlib='$BIN/llvm-ranlib' --strip=true --host-cc=cc \
        --extra-cflags='$flags -I$prefix/include -I$BRIDGE' --extra-ldflags='-L$prefix/lib' --pkg-config=pkg-config --pkg-config-flags=--static \
        --disable-everything --disable-autodetect --disable-shared --enable-static --enable-pic --disable-doc --disable-debug --disable-ffplay --enable-indev=lavfi --enable-small \
        --enable-pthreads --enable-zlib --enable-iconv --enable-libxml2 --enable-mediacodec --enable-jni --enable-libvpx --enable-libopus --enable-libmp3lame \
        --enable-parsers --enable-bsfs --enable-demuxer='$DEMUXERS' --enable-muxer='$MUXERS' --enable-decoder='$DECODERS' --enable-encoder='$ENCODERS' \
        --enable-protocol='$PROTOCOLS' --enable-filter='$FILTERS' || { tail -40 ffbuild/config.log; false; }"
    grep -q '^#define FFMPEG_LICENSE "LGPL' "$build/ffmpeg/config.h" || die "FFmpeg is not under the LGPL"
    local item
    for item in $(tr ',' ' ' <<< "$DEMUXERS" | sed 's/[^ ]*/&_DEMUXER/g') $(tr ',' ' ' <<< "$MUXERS" | sed 's/[^ ]*/&_MUXER/g') $(tr ',' ' ' <<< "$DECODERS" | sed 's/[^ ]*/&_DECODER/g') $(tr ',' ' ' <<< "$ENCODERS" | sed 's/[^ ]*/&_ENCODER/g') $(tr ',' ' ' <<< "$FILTERS" | sed 's/[^ ]*/&_FILTER/g'); do
        grep -q "^#define CONFIG_${item^^} 1" "$build/ffmpeg/config_components.h" || echo "    not in it: $item"
    done
    python3 -I "$BRIDGE/unpath.py" "$build/ffmpeg/config.h" "$INDIUM_HOME/" "$ANDROID_NDK_HOME"
    log "$abi: ffmpeg"
    # The programs are not linked: `true` stands in for the linker.
    make -C "$build/ffmpeg" -j"$JOBS" LD=true ffmpeg_g ffprobe_g > "$build/ffmpeg.log" 2>&1 || { grep -E '\berror|Error' "$build/ffmpeg.log" | head -20; die "ffmpeg failed for $abi: $build/ffmpeg.log"; }

    log "$abi: libindiumffmpeg.so"
    local copies=() copy shared=() own=() objects source
    mapfile -t shared < <(find "$build/ffmpeg/fftools" -name '*.o' ! -name 'ff*.o' ! -path '*/graph/*' ! -path '*/resources/*' ! -name '*queue.o')
    mapfile -t own < <(find "$build/ffmpeg/fftools" -name '*.o' ! -name 'ffprobe.o' \( -name 'ff*.o' -o -path '*/graph/*' -o -path '*/resources/*' -o -name '*queue.o' \))
    # Two of ffmpeg, so that a quick job need not wait for a long one.
    for copy in ffmpeg1 ffmpeg2 ffprobe; do
        objects=("${own[@]}")
        [[ "$copy" == ffprobe ]] && objects=("$build/ffmpeg/fftools/ffprobe.o")
        "$BIN/ld.lld" -r -o "$build/$copy.o" "${objects[@]}" "${shared[@]}"
        # Its names become its own, and its variables get memory of their own (runs.cpp).
        "$BIN/llvm-objcopy" --keep-global-symbol=nobodys --rename-section ".data=tool_${copy}_data" --rename-section ".bss=tool_${copy}_bss" "$build/$copy.o"
        # Whatever else can be written would stay as the run before left it.
        local written; written="$("$BIN/llvm-readelf" -SW "$build/$copy.o" | sed 's/^ *\[ *[0-9]*\] *//' | awk '$7 ~ /W/ && $5 !~ /^0+$/ && $1 !~ /^(tool_.*|\.data\.rel\.ro.*|\.init_array.*)$/ {print $1}' | sort -u)"
        [[ -z "$written" ]] || die "$copy has variables in $(echo $written)"
        copies+=("$build/$copy.o")
    done
    for source in mediagate runs; do
        # shellcheck disable=SC2086
        "$cxx" $flags -std=c++17 -Os -I"$SRC/ffmpeg" -I"$build/ffmpeg" -c "$BRIDGE/$source.cpp" -o "$build/$source.o"
    done
    printf '{ global: indium_media_run; indium_media_stop; indium_media_resume; indium_media_version; local: *; };\n' > "$build/exports"
    mkdir -p "$OUT/$abi/lib" "$OUT/$abi/include"
    "$cxx" -shared -o "$build/libindiumffmpeg.so" -Wl,-soname,libindiumffmpeg.so -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections -Wl,-z,nostart-stop-gc -Wl,-z,start-stop-visibility=hidden -Wl,--version-script="$build/exports" -Wl,-z,max-page-size=16384 -static-libstdc++ \
        "$build/mediagate.o" "$build/runs.o" "${copies[@]}" "$build"/ffmpeg/libav{device,filter,format,codec}/*.a "$build"/ffmpeg/libsw{scale,resample}/*.a "$build"/ffmpeg/libavutil/libavutil.a \
        "$prefix"/lib/lib{vpx,opus,mp3lame}.a "$xml/libxml2.a" -lz -lm -lmediandk -landroid -llog
    local left; left="$("$BIN/llvm-nm" -D --undefined-only --format=just-symbols "$build/libindiumffmpeg.so" | grep -xE "($BANNED)(@.*)?" || true)"
    [[ -z "$left" ]] || die "calls that do not go through the app in $abi: $(echo $left)"
    "$BIN/llvm-strip" --strip-unneeded -o "$OUT/$abi/lib/libindiumffmpeg.so" "$build/libindiumffmpeg.so"
    cp "$BRIDGE/indiummedia.h" "$OUT/$abi/include/"
    printf '%s: %s KB\n' "$abi" "$(($(stat -c %s "$OUT/$abi/lib/libindiumffmpeg.so") / 1024))"
    echo "$CURRENT" > "$OUT/$abi/fingerprint"
}
LIBXML_INCLUDE="${LIBXML_INCLUDE:-/usr/include/libxml2}"
[[ -f "$LIBXML_INCLUDE/libxml/tree.h" ]] || die "there is no libxml/tree.h (libxml2-dev)"
abi=arm64-v8a
[[ $force == 0 && "$(cat "$OUT/$abi/fingerprint" 2> /dev/null)" == "$CURRENT" ]] && { echo "$abi is up to date"; exit; }
build "$abi" aarch64 aarch64-linux-android aarch64 arm64-android-gcc
