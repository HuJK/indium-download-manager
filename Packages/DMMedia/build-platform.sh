#!/bin/bash
# Builds what is behind /dev/video0 and /dev/video1 of the Linux environment for the platforms that are not Apple's: one
# shared library with FFmpeg's libavcodec inside, which has `indium_media_video` (Bridge/indiummedia.h). An app hands that to
# the backend once, before the first container starts: ilx_set_video(indium_media_video()).
#
#   build-platform.sh linux-arm64|linux-x64|android-arm64|windows-x64|windows-arm64|macos-arm64 [OUT]
#
# The first two on such a machine or in such a container; the others are cross-built. macos-arm64 is for tests on a Mac; the
# app has IndiumMedia.framework there (scripts/build-ffmpeg.sh), with the same sources and the whole of FFmpeg.
#
# The hardware does it where there is some (Bridge/videohardware.h), found out on the machine it runs on:
#
#   Android   MediaCodec                     decodes and encodes what the device can
#   Windows   Direct3D 11, Media Foundation  decodes H.264, HEVC, VP9, AV1, MPEG-2; encodes H.264, HEVC
#   Linux     VA-API (Intel, AMD), NVDEC and NVENC (NVIDIA)   decode H.264, HEVC, VP8, VP9, AV1, MPEG-2; encode H.264, HEVC,
#             (VP8, VP9 with VA-API)
#             the system's /dev/video* (ARM boards and laptops)   decode H.264, HEVC, VP8, VP9; encode H.264, HEVC, VP8
#   Mac       VideoToolbox                   decodes H.264, HEVC, VP9, AV1; encodes H.264, HEVC
#
# On Linux the drivers' libraries are found when they are needed; there need be none, neither here nor where it runs.
#
# Behind that, everything is done without:
#
#   decodes: H.264, HEVC, VP8, VP9, MPEG-2, MPEG-4 (libavcodec), AV1 (dav1d)
#   encodes: H.264 (OpenH264), HEVC (Kvazaar), VP8, VP9 (libvpx)
#
# FFmpeg is configured for the LGPL; the others are BSD.
#
#   CACHE            the archives of the sources; what is missing is downloaded (default: Vendor/.cache)
#   WORK             the build folder (default: Packages/DMMedia/.build-platform/PLATFORM)
#   SRC              the unpacked sources, which several platforms can share (default: WORK/src)
#   MESON            meson to use (default: from PATH). Also needed: make, ninja, pkg-config, perl, python3
#   NASM             nasm to use, for x64 (default: from PATH, otherwise it is built)
#   ANDROID_NDK_HOME, ANDROID_MIN (default: 29)
#   CC, CXX, AR      for Linux and Windows. Windows on arm64 needs a mingw with clang (llvm-mingw, zig)
#   LINUX_INCLUDE    the folder with indium_linux.h (default: Linux/include)
#   CODECS_ONLY      set: only what FFmpeg takes from others, in WORK/prefix (for LinuxApp/scripts/build-ffmpeg.sh)
#   NO_HARDWARE      set: without the platform's hardware
set -euo pipefail

SOURCES=(
    "ffmpeg ffmpeg-9.1.tar.xz 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433 https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz"
    "vpx libvpx-1.17.0.tar.gz 1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz"
    "dav1d dav1d-1.5.5.tar.xz ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e https://downloads.videolan.org/pub/videolan/dav1d/1.5.5/dav1d-1.5.5.tar.xz"
    "openh264 openh264-2.7.0.tar.gz 5178775c8b440073e70920e97d195efff721c0e56d0a78cc82c919e95d54924d https://github.com/cisco/openh264/archive/refs/tags/v2.7.0.tar.gz"
    "kvazaar kvazaar-2.3.2.tar.xz 35e506a6d2be9ae343f17787eb80fa214492b276e9c88b6e93749050ae380070 https://github.com/ultravideo/kvazaar/releases/download/v2.3.2/kvazaar-2.3.2.tar.xz"
)
# The headers of the drivers' libraries on Linux.
LINUX_SOURCES=(
    "libva libva-2.24.1.tar.bz2 eec6050b52876f229bd35e9df17cd31a06785e18e6f7990c445b584628483d67 https://github.com/intel/libva/releases/download/2.24.1/libva-2.24.1.tar.bz2"
    "nvidia nv-codec-headers-12.0.16.2.tar.gz 1b2d1aac6c1baa2c54459081f78ac2a4e4fb8be7760bdef5862e7fde9803cd1e https://github.com/FFmpeg/nv-codec-headers/releases/download/n12.0.16.2/nv-codec-headers-12.0.16.2.tar.gz"
)
NASM_SOURCE="nasm nasm-3.01.tar.xz b7324cbe86e767b65f26f467ed8b12ad80e124e3ccb89076855c98e43a9eddd4 https://www.nasm.us/pub/nasm/releasebuilds/3.01/nasm-3.01.tar.xz"

here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/../.." && pwd)"; bridge="$here/Bridge"
platform="${1:?linux-arm64, linux-x64, android-arm64, windows-x64, windows-arm64 or macos-arm64}"
WORK="${WORK:-$here/.build-platform/$platform}"; mkdir -p "$WORK"; WORK="$(cd "$WORK" && pwd)"
out="${2:-$WORK/out}"; mkdir -p "$out"; out="$(cd "$out" && pwd)"
CACHE="${CACHE:-$root/Vendor/.cache}"; SRC="${SRC:-$WORK/src}"; mkdir -p "$CACHE" "$SRC"
linux_include="${LINUX_INCLUDE:-$root/Linux/include}"
read -r -a meson <<< "${MESON:-meson}"
prefix="$WORK/prefix"; mkdir -p "$prefix/lib/pkgconfig" "$prefix/include"
jobs="$(getconf _NPROCESSORS_ONLN)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- the platform ---
name=libindium_media.so host='' cross_make='' avx='' configure=() link=()
# The platform's hardware: arguments for FFmpeg's configure, and which sources of Bridge.
hardware=() sources=()
each() { local suffix="$1" list=''; shift; for one in "$@"; do list+=",$one$suffix"; done; echo "${list#,}"; }
# What a whole decoder of the system's is told of a stream (videoheaders.c).
readers=(--enable-parser=h264,hevc,vp8,av1 --enable-bsf=h264_metadata,vp9_metadata)
case "$platform" in *-x64) cpu=x86_64 ;; *) cpu=aarch64 ;; esac
case "$platform" in
linux-*)
    CC="${CC:-clang}" CXX="${CXX:-clang++}" AR="${AR:-ar}" NM="${NM:-nm}" RANLIB="${RANLIB:-ranlib}"
    vpx=x86_64-linux-gcc; [ $cpu = x86_64 ] || vpx=arm64-linux-gcc
    configure=(--target-os=linux)
    hardware=(--enable-vaapi --enable-ffnvcodec --enable-cuda --enable-nvdec --enable-nvenc --enable-v4l2-m2m
        --enable-hwaccel="$(each _vaapi h264 hevc vp8 vp9 av1 mpeg2),$(each _nvdec h264 hevc vp8 vp9 av1 mpeg2)" --enable-decoder="av1,$(each _v4l2m2m h264 hevc vp8 vp9)"
        --enable-encoder="$(each _vaapi h264 hevc vp8 vp9),h264_nvenc,hevc_nvenc,$(each _v4l2m2m h264 hevc vp8)" "${readers[@]}")
    sources=(vaapi nvidia v4l2host videoheaders videoguard)
    [ -n "${NO_HARDWARE:-}${CODECS_ONLY:-}" ] || SOURCES+=("${LINUX_SOURCES[@]}") ;;
android-arm64)
    bin="$(ls -d "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin | head -1)"
    CC="$bin/aarch64-linux-android${ANDROID_MIN:-29}-clang" CXX="$bin/aarch64-linux-android${ANDROID_MIN:-29}-clang++" AR="$bin/llvm-ar" NM="$bin/llvm-nm" RANLIB="$bin/llvm-ranlib"
    vpx=arm64-android-gcc host=aarch64-linux-android system=android kernel=linux
    configure=(--target-os=android --enable-cross-compile)
    hardware=(--enable-jni --enable-mediacodec --enable-decoder="$(each _mediacodec h264 hevc vp8 vp9 av1)" --enable-encoder="$(each _mediacodec h264 hevc vp8 vp9)" "${readers[@]}")
    sources=(mediacodec videoheaders)
    link=(-lmediandk -landroid -llog) ;;
windows-*)
    if [ $cpu = x86_64 ]; then CC="${CC:-$cpu-w64-mingw32-gcc}" CXX="${CXX:-$cpu-w64-mingw32-g++}" vpx=x86_64-win64-gcc
    else CC="${CC:-$cpu-w64-mingw32-clang}" CXX="${CXX:-$cpu-w64-mingw32-clang++}" vpx=arm64-win64-gcc; fi
    AR="${AR:-$cpu-w64-mingw32-ar}" NM="${NM:-$cpu-w64-mingw32-nm}" RANLIB="${RANLIB:-$cpu-w64-mingw32-ranlib}"
    name=indium_media.dll host=$cpu-w64-mingw32 system=windows kernel=nt
    # Windows aligns the stack to 16 bytes, and GCC does not know it: what it keeps there for AVX it moves as if it were 32.
    [ $cpu != x86_64 ] || avx=-Wa,-muse-unaligned-vector-move
    configure=(--target-os=mingw32 --enable-cross-compile)
    hardware=(--enable-d3d11va --enable-mediafoundation --enable-decoder=av1 --enable-hwaccel="$(each _d3d11va h264 hevc vp9 av1 mpeg2),$(each _d3d11va2 h264 hevc vp9 av1 mpeg2)" --enable-encoder=h264_mf,hevc_mf)
    sources=(d3d11 videoguard)
    link=(-lmfuuid -lstrmiids -luuid -luser32) ;;
macos-arm64)
    CC="${CC:-clang}" CXX="${CXX:-clang++}" AR=ar NM=nm RANLIB=ranlib
    vpx=arm64-darwin24-gcc name=libindium_media.dylib
    configure=(--target-os=darwin)
    hardware=(--enable-videotoolbox --enable-decoder=av1 --enable-hwaccel="$(each _videotoolbox h264 hevc vp9 av1)" --enable-encoder=h264_videotoolbox,hevc_videotoolbox)
    sources=(videotoolbox)
    link=(-framework VideoToolbox -framework CoreVideo -framework CoreMedia -framework CoreFoundation -framework CoreServices) ;;
*) echo "unknown platform $platform" >&2; exit 2 ;;
esac

if [ -n "${NO_HARDWARE:-}" ]; then
    hardware=() sources=() link=()
    case "$platform" in linux-*|windows-*) sources=(videoguard) ;; esac
fi

# --- sources ---
digest() { python3 -I -c 'import hashlib, sys; print(hashlib.sha256(b"".join(open(name, "rb").read() for name in sys.argv[1:])).hexdigest())' "$@"; }
unpack() { # name archive sha256 url: with our patches, patches/NAME-*.patch
    local patches=() patch mark="$3"
    for patch in "$here/patches/$1"-*.patch; do [ ! -f "$patch" ] || patches+=("$patch"); done
    [ ${#patches[@]} = 0 ] || mark+=" $(digest "${patches[@]}")"
    [ "$(cat "$SRC/$1/.done" 2> /dev/null)" = "$mark" ] && return
    if [ ! -f "$CACHE/$2" ]; then
        echo "downloading $2"
        curl -fsSL --retry 3 -o "$CACHE/$2.part" "$4"
        mv "$CACHE/$2.part" "$CACHE/$2"
    fi
    [ "$(digest "$CACHE/$2")" = "$3" ] || die "$2 is not the file it should be"
    rm -rf "${SRC:?}/$1"; mkdir -p "$SRC/$1"
    tar -xf "$CACHE/$2" -C "$SRC/$1" --strip-components 1
    for patch in ${patches[@]+"${patches[@]}"}; do patch -s -p1 -d "$SRC/$1" < "$patch" || die "$patch does not fit"; done
    echo "$mark" > "$SRC/$1/.done"
}
for source in "${SOURCES[@]}"; do
    # shellcheck disable=SC2086
    unpack $source
done

step() { # name, folder, command: once, unless it failed or the command became another
    [ "$(cat "$WORK/$1.done" 2> /dev/null)" = "$3" ] && return
    echo "$platform: $1"
    rm -rf "${2:?}"; mkdir -p "$2"
    (cd "$2" && eval "$3") > "$WORK/$1.log" 2>&1 || { grep -iE '\berror' "$WORK/$1.log" | head -20; tail -5 "$WORK/$1.log"; die "$1 failed: $WORK/$1.log"; }
    printf '%s\n' "$3" > "$WORK/$1.done"
}

# Assembly for x64 needs nasm: without, everything is several times slower.
if [ $cpu = x86_64 ]; then
    NASM="${NASM:-$(command -v nasm || true)}"
    if [ -z "$NASM" ]; then
        # shellcheck disable=SC2086
        unpack $NASM_SOURCE
        step nasm "$WORK/nasm" "env -u CC -u CXX -u AR -u RANLIB CC=cc '$SRC/nasm/configure' && make -j$jobs nasm"
        NASM="$WORK/nasm/nasm"
    fi
    PATH="$(cd "$(dirname "$NASM")" && pwd):$PATH"
fi
export PATH

# --- the codecs ---
cat > "$WORK/cross.txt" <<CROSS
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
nm = '$NM'
[host_machine]
system = '${system:-linux}'
kernel = '${kernel:-linux}'
cpu_family = '$cpu'
cpu = '$cpu'
endian = 'little'
[properties]
needs_exe_wrapper = true
CROSS
cross=(); [ -z "$host" ] || cross=(--cross-file "$WORK/cross.txt")
step dav1d "$WORK/dav1d" "$([ -n "$host" ] || echo "CC='$CC' CXX='$CXX'") ${meson[*]} setup . '$SRC/dav1d' ${cross[*]-} --prefix='$prefix' --libdir=lib --default-library=static --buildtype=release \
    -Db_staticpic=true -Denable_tools=false -Denable_tests=false && ninja install"

as="$CC -c"; [ $cpu != x86_64 ] || as=nasm
[ "$as" = nasm ] || cross_make="AS='$as'"
step vpx "$WORK/vpx" "CC='$CC' CXX='$CXX' AR='$AR' NM='$NM' LD='$CXX' STRIP=true RANLIB='$RANLIB' $cross_make '$SRC/vpx/configure' --target=$vpx --prefix='$prefix' $([ -z "$avx" ] || echo --extra-cflags=$avx --extra-cxxflags=$avx) $([ $cpu != x86_64 ] || echo --as=nasm) \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-shared --enable-static --enable-pic --disable-webm-io --disable-libyuv --disable-vp8-decoder --disable-vp9-decoder \
    --enable-vp8-encoder --enable-vp9-encoder --enable-runtime-cpu-detect && python3 -I '$bridge/unpath.py' vpx_config.c '$WORK/' '$SRC/' && make -j$jobs && make install"

# The build files of the last two want more than the libraries. `compile` reads "command<tab>file" and makes an archive.
compile() { # archive
    local command file object objects=()
    {
        printf 'library:\n'
        while IFS="$(printf '\t')" read -r command file; do
            object="$(echo "${file#"$SRC/"}" | tr / _).o"; objects+=("$object")
            printf 'library: %s\n%s: %s\n\t%s $< -o $@\n' "$object" "$object" "$file" "$command"
        done
    } > Makefile
    make -j"$jobs" library && rm -f "$1" && "$AR" rcs "$1" "${objects[@]}"
}
found() { local command="$1"; shift; find "$@" | sort | while IFS= read -r file; do printf '%s\t%s\n' "$command" "$file"; done; }

kvazaar() {
    local s="$SRC/kvazaar/src" c="$CC -std=gnu99 -O3 -DNDEBUG -fPIC -fvisibility=hidden -w $avx -DKVZ_STATIC_LIB -I$SRC/kvazaar/src -I$SRC/kvazaar/src/extras"
    # Whoever closes an encoder destroys locks that are for all of them: twice is too often for Android, which ends the app.
    # They are for a file with statistics, which is not made here.
    perl -ni -e 'print unless /^  kvz_close_rdcost_outfiles\(\);$/' "$s/encoder.c"
    {
        found "$c -c" "$s" -maxdepth 1 -name '*.c' ! -name cli.c ! -name encmain.c ! -name yuv_io.c
        found "$c -c" "$s/extras/libmd5.c" "$s/strategies" -maxdepth 1 -name '*.c'
        found "$c -c" "$s/strategies/generic" -name '*.c'
        # Those of another processor are empty, but have to be there.
        local sse2='' sse41='' avx2=''
        [ $cpu != x86_64 ] || sse2=-msse2 sse41=-msse4.1 avx2='-mavx2 -mbmi -mpopcnt -mlzcnt -mbmi2'
        found "$c -c" "$s/strategies/altivec" -name '*.c'
        found "$c $sse2 -c" "$s/strategies/sse2" -name '*.c'
        found "$c $sse41 -c" "$s/strategies/sse41" -name '*.c'
        found "$c $avx2 -c" "$s/strategies/avx2" -name '*.c'
    } | compile "$prefix/lib/libkvazaar.a" || return 1
    cp "$s/kvazaar.h" "$prefix/include/"
    printf 'Name: kvazaar\nDescription: HEVC encoder\nVersion: 2.3.2\nLibs: -L%s/lib -lkvazaar -lm %s\nCflags: -I%s/include -DKVZ_STATIC_LIB\n' "$prefix" "$threads" "$prefix" > "$prefix/lib/pkgconfig/kvazaar.pc"
}
threads=-lpthread; [ "$platform" != android-arm64 ] || threads=''
step kvazaar "$WORK/kvazaar" kvazaar

# Only OpenH264's encoder.
openh264() {
    local s="$SRC/openh264/codec" flags="-O3 -DNDEBUG -fPIC -fvisibility=hidden -fno-strict-aliasing -w" folder
    for folder in api/wels common/inc encoder/core/inc encoder/plus/inc processing/interface processing/src/common processing/src/adaptivequantization processing/src/downsample processing/src/scrolldetection processing/src/vaacalc; do flags+=" -I$s/$folder"; done
    [ $cpu = x86_64 ] && flags+=" -DX86_ASM -DHAVE_AVX2" || flags+=" -DHAVE_NEON_AARCH64 -I$s/common/arm64"
    {
        found "$CXX $flags -fno-exceptions -fno-rtti -c" "$s/common" "$s/encoder" "$s/processing" -name '*.cpp' ! -name DllEntry.cpp
        if [ $cpu = x86_64 ]; then
            local format='-f elf64 -DUNIX64'; [ "${system:-}" != windows ] || format='-f win64 -DWIN64'
            found "nasm $format -DHAVE_AVX2 -i $s/common/x86/" "$s/common" "$s/encoder" "$s/processing" -path '*/x86/*.asm' ! -name asm_inc.asm
        else
            found "$CC $flags -c" "$s/common" "$s/encoder" "$s/processing" -path '*/arm64/*.S' ! -name '*common_macro.S'
        fi
    } | compile "$prefix/lib/libopenh264.a" || return 1
    mkdir -p "$prefix/include/wels" && cp "$s"/api/wels/*.h "$prefix/include/wels/"
    printf 'Name: openh264\nDescription: H.264 encoder\nVersion: 2.7.0\nLibs: -L%s/lib -lopenh264 %s\nCflags: -I%s/include\n' "$prefix" "$cxx_library" "$prefix" > "$prefix/lib/pkgconfig/openh264.pc"
}
case "$platform" in macos-*) cxx_library=-lc++ ;; android-*) cxx_library='-lc++_static -lc++abi' ;; windows-arm64) cxx_library=-lc++ ;; *) cxx_library=-lstdc++ ;; esac
step openh264 "$WORK/openh264" openh264

[ -z "${CODECS_ONLY:-}" ] || exit 0

# What is there of the drivers' libraries when FFmpeg is built: our own in the place of libva, and NVIDIA's headers.
if [ "${platform%%-*}" = linux ] && [ -z "${NO_HARDWARE:-}" ]; then
    drivers() {
        mkdir -p "$prefix/include/va" && cp "$SRC"/libva/va/*.h "$SRC/libva/va/drm/va_drm.h" "$prefix/include/va/" && cp -R "$SRC/nvidia/include/ffnvcodec" "$prefix/include/"
        "$CC" -std=gnu17 -O2 -fPIC -fvisibility=hidden -Wall -Wextra -I"$prefix/include" -c "$bridge/valibrary.c" -o valibrary.o && rm -f "$prefix/lib/libva.a" && "$AR" rcs "$prefix/lib/libva.a" valibrary.o || return 1
        printf 'Name: libva\nDescription: found at run time\nVersion: 1.24.0\nLibs: -L%s/lib -lva -ldl -lpthread\nCflags: -I%s/include\n' "$prefix" "$prefix" > "$prefix/lib/pkgconfig/libva.pc"
        cp "$prefix/lib/pkgconfig/libva.pc" "$prefix/lib/pkgconfig/libva-drm.pc"
        printf 'Name: ffnvcodec\nDescription: headers\nVersion: 12.0.16.2\nCflags: -I%s/include\n' "$prefix" > "$prefix/lib/pkgconfig/ffnvcodec.pc"
    }
    step "drivers" "$WORK/drivers" "drivers # $(digest "$bridge/valibrary.c")"
fi

# --- FFmpeg ---
# Without parsers and formats: a program in the container gives whole pictures, and takes them.
step configure "$WORK/ffmpeg" "PKG_CONFIG_LIBDIR='$prefix/lib/pkgconfig' '$SRC/ffmpeg/configure' --prefix='$prefix' --arch=$cpu ${configure[*]} --cc='$CC' --cxx='$CXX' --ld='$CC' --ar='$AR' --nm='$NM' --ranlib='$RANLIB' --strip=true --host-cc=cc \
    --pkg-config=pkg-config --pkg-config-flags=--static --extra-cflags='-I$prefix/include -fvisibility=hidden' --extra-ldflags='-L$prefix/lib' --extra-libs='-lm' \
    --disable-everything --disable-autodetect --disable-programs --disable-doc --disable-debug --disable-shared --enable-static --enable-pic --disable-network \
    --disable-avformat --disable-avfilter --disable-avdevice --disable-swresample --enable-swscale $([[ "$platform" = windows-* ]] && echo --enable-w32threads || echo --enable-pthreads) \
    --enable-libdav1d --enable-libvpx --enable-libopenh264 --enable-libkvazaar --enable-decoder=h264,hevc,vp8,vp9,mpeg2video,mpeg4,libdav1d \
    --enable-encoder=libopenh264,libkvazaar,libvpx_vp8,libvpx_vp9 --enable-bsf=hevc_metadata ${hardware[*]-} || { tail -40 ffbuild/config.log; false; }"
grep -q '^#define FFMPEG_LICENSE "LGPL' "$WORK/ffmpeg/config.h" || die "FFmpeg is not under the LGPL"
# Both write how they were configured into the library, with the paths of this computer.
python3 -I "$bridge/unpath.py" "$WORK/ffmpeg/config.h" "$WORK/" "$SRC/"
[ -z "${ANDROID_NDK_HOME:-}" ] || python3 -I "$bridge/unpath.py" "$WORK/ffmpeg/config.h" "$ANDROID_NDK_HOME/" "$SRC/"
echo "$platform: ffmpeg"
make -C "$WORK/ffmpeg" -j"$jobs" > "$WORK/ffmpeg.log" 2>&1 || { grep -E '\berror|Error' "$WORK/ffmpeg.log" | head -20; die "ffmpeg failed: $WORK/ffmpeg.log"; }

# --- the library ---
objects=()
for source in videodevice videocodec videohardware videoonly ${sources[@]+"${sources[@]}"}; do
    "$CC" -std=gnu17 -O2 -fPIC -fvisibility=hidden -Wall -Wextra ${NO_HARDWARE:+-DINDIUM_NO_HARDWARE} -DINDIUM_MEDIA_BUILD -I"$linux_include" -I"$SRC/ffmpeg" -I"$WORK/ffmpeg" -I"$prefix/include" -c "$bridge/$source.c" -o "$WORK/$source.o"
    objects+=("$WORK/$source.o")
done
inputs=("${objects[@]}" "$WORK"/ffmpeg/libswscale/libswscale.a "$WORK"/ffmpeg/libavcodec/libavcodec.a "$WORK"/ffmpeg/libavutil/libavutil.a "$prefix"/lib/libdav1d.a "$prefix"/lib/libvpx.a "$prefix"/lib/libopenh264.a "$prefix"/lib/libkvazaar.a)
[ ! -f "$prefix/lib/libva.a" ] || inputs+=("$prefix/lib/libva.a")
case "$platform" in
macos-*)
    "$CXX" -dynamiclib -install_name "@rpath/$name" -o "$out/$name" "${inputs[@]}" '-Wl,-exported_symbol,_indium_media_*' -Wl,-dead_strip ${link[@]+"${link[@]}"} ;;
windows-*)
    "$CXX" -static -shared -s -o "$out/$name" -Wl,--start-group "${inputs[@]}" -Wl,--end-group -Wl,--out-implib,"$out/libindium_media.dll.a" -Wl,--gc-sections ${LDFLAGS:-} ${link[@]+"${link[@]}"} -lbcrypt -lole32 -lpsapi ;;
*)
    printf '{ global: indium_media_*; local: *; };\n' > "$WORK/exports.map"
    extra=(-static-libstdc++ -lpthread -ldl); [ "$platform" != android-arm64 ] || extra=(-static-libstdc++ -Wl,-z,max-page-size=16384)
    [ "$platform" = android-arm64 ] || extra+=(-static-libgcc)
    "$CXX" -shared -s -Wl,-soname,"$name" -o "$out/$name" -Wl,--start-group "${inputs[@]}" -Wl,--end-group -Wl,--version-script="$WORK/exports.map" -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections ${link[@]+"${link[@]}"} -lm "${extra[@]}" ;;
esac
cp "$bridge/indiummedia.h" "$out/"

# The program that tells whether a machine's hardware does its work (Bridge/videotest.c).
"$CC" -std=gnu17 -O2 -Wall -Wextra -I"$SRC/ffmpeg" -I"$WORK/ffmpeg" -c "$bridge/videotest.c" -o "$WORK/videotest.o"
case "$platform" in
macos-*) "$CXX" -o "$out/videotest" "$WORK/videotest.o" "${inputs[@]}" -Wl,-dead_strip ${link[@]+"${link[@]}"} ;;
windows-*) "$CXX" -static -s -o "$out/videotest.exe" "$WORK/videotest.o" -Wl,--start-group "${inputs[@]}" -Wl,--end-group -Wl,--gc-sections ${LDFLAGS:-} ${link[@]+"${link[@]}"} -lbcrypt -lole32 -lpsapi ;;
*) "$CXX" -s -o "$out/videotest" "$WORK/videotest.o" -Wl,--start-group "${inputs[@]}" -Wl,--end-group -Wl,--gc-sections ${link[@]+"${link[@]}"} -lm "${extra[@]}" ;;
esac
echo "built $out/$name"
