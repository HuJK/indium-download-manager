#!/usr/bin/env bash
# Builds the media core, Vendor/IndiumMedia.xcframework: FFmpeg with its command-line tools ffmpeg and ffprobe, made to
# run inside the app (Packages/DMMedia/Bridge), for iOS, the simulator and macOS (for `swift test`), all arm64. Both
# editions have it. One dynamic framework per platform.
#
# - FFmpeg is configured for the LGPL (no --enable-gpl, no x264): H.264, HEVC and ProRes are encoded by VideoToolbox.
#   libvpx, Opus and LAME encode VP8, VP9, Opus and MP3.
# - What is changed: libavformat/http.c is replaced (the app opens http and https), the protocol `indium:` is added, and
#   four small places of the tools that only make sense in a program of their own (`change` below).
# - Its files and connections go through the app without a change: everything is linked into one framework with functions
#   of the system's names (Packages/NativeGate/gate_replaces.cpp), and what is left over makes the build fail.
#
# Sources are checked against the sha256 below and kept in Vendor/.cache. Nothing is done when this script, the bridge
# and Xcode are unchanged since the last build.
#
# Usage: scripts/build-ffmpeg.sh [--force] [--clean]
set -euo pipefail

SOURCES=(
    "ffmpeg ffmpeg-9.1.tar.xz 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433 https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz"
    "vpx libvpx-1.17.0.tar.gz 1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz"
    "opus opus-1.6.1.tar.gz 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1 https://ftp.osuosl.org/pub/xiph/releases/opus/opus-1.6.1.tar.gz"
    "lame lame-4.1.tar.gz 9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11 https://downloads.sourceforge.net/project/lame/lame/4.1/lame-4.1.tar.gz"
)
FFMPEG_VERSION=9.1
IOS_MIN=17.0
MACOS_MIN=14.0

# What is in it. Everything else is left out: these read files of strangers.
list() { printf '%s\n' "$@" | paste -sd, -; }
DEMUXERS="$(list aac ac3 aiff amr ape apng asf ass av1 avi caf concat dash dts eac3 ffmetadata flac flv gif h264 hevc hls image2 image2pipe \
    image_bmp_pipe image_gif_pipe image_jpeg_pipe image_png_pipe image_webp_pipe ivf live_flv loas lrc m4v matroska mjpeg mov mp3 mpegps mpegts \
    mpegvideo obu ogg pcm_alaw pcm_f32le pcm_mulaw pcm_s16be pcm_s16le pcm_s24le pcm_s32le rawvideo rm rtp rtsp sdp srt truehd tta vobsub w64 wav webvtt wv xwma yuv4mpegpipe)"
MUXERS="$(list ac3 adts aiff apng ass avi caf eac3 ffmetadata flac flv framecrc framemd5 gif h264 hevc hls image2 image2pipe ipod m4v matroska matroska_audio mjpeg \
    mov mp3 mp4 mpegts null oga ogg ogv opus pcm_s16le rawvideo segment srt stream_segment tee tgp tta w64 wav webm webvtt wv yuv4mpegpipe)"
DECODERS="$(list aac aac_at aac_latm ac3 adpcm_ima_qt adpcm_ima_wav adpcm_ms alac amrnb amrwb ape apng ass av1 bmp cinepak cook dca dvbsub dvdsub dvvideo eac3 ffv1 flac \
    flashsv flashsv2 flv gif h261 h263 h263i h263p h264 hevc huffyuv mjpeg mlp movtext mp1float mp2float mp3float mpeg1video mpeg2video mpeg4 msmpeg4v1 msmpeg4v2 msmpeg4v3 msvideo1 \
    opus pcm_alaw pcm_bluray pcm_dvd pcm_f32be pcm_f32le pcm_f64le pcm_mulaw pcm_s16be pcm_s16le pcm_s24be pcm_s24le pcm_s32be pcm_s32le pcm_s8 pcm_u8 pgssub png prores qtrle rawvideo \
    rv10 rv20 rv30 rv40 srt ssa subrip svq1 svq3 text theora truehd tta vc1 vorbis vp3 vp6 vp6a vp6f vp8 vp9 wavpack webp webvtt wmalossless wmapro wmav1 wmav2 wmv1 wmv2 wmv3 wrapped_avframe zlib)"
ENCODERS="$(list aac aac_at ac3 alac apng ass bmp eac3 ffv1 flac gif h264_videotoolbox hevc_videotoolbox libmp3lame libopus libvpx_vp8 libvpx_vp9 mjpeg movtext mpeg4 \
    pcm_f32le pcm_s16be pcm_s16le pcm_s24le pcm_s32le png prores_videotoolbox rawvideo srt ssa subrip text tta wavpack webvtt wrapped_avframe)"
HWACCELS="$(list av1_videotoolbox h263_videotoolbox h264_videotoolbox hevc_videotoolbox mpeg1_videotoolbox mpeg2_videotoolbox mpeg4_videotoolbox prores_videotoolbox vp9_videotoolbox)"
PROTOCOLS="$(list async concat concatf crypto data file http https indium rtmp rtp srtp subfile tcp tee udp)"
FILTERS="$(list acompressor acrossfade adelay aevalsrc afade aformat alimiter aloop amerge amix anequalizer anull anullsink anullsrc apad areverse aresample aselect asetnsamples asetpts asetrate \
    asettb asplit astats atempo atrim bass bwdif channelmap channelsplit color colorchannelmixer concat copy crop cropdetect curves deband dynaudnorm ebur128 eq equalizer fade fieldorder \
    format fps framerate gblur hflip highpass hqdn3d hstack hue hwdownload hwupload loop loudnorm lowpass metadata negate noformat null nullsink nullsrc overlay pad palettegen paletteuse pan replaygain \
    reverse rotate scale scale_vt select setdar setpts setrange setsar settb showinfo silencedetect silenceremove sine split testsrc testsrc2 thumbnail tile tonemap transpose transpose_vt treble trim unsharp vflip volume \
    volumedetect vstack xfade xstack yadif)"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BRIDGE="$ROOT/Packages/DMMedia/Bridge"
GATE="$ROOT/Packages/NativeGate"
CACHE="$ROOT/Vendor/.cache"
WORK="$ROOT/Vendor/.build-ffmpeg"
SRC="$WORK/src"
OUT="$ROOT/Vendor/IndiumMedia.xcframework"
JOBS="$(sysctl -n hw.ncpu)"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '\033[1m==> %s\033[0m\n' "$*"; }
for tool in cmake ninja xcrun xcodebuild curl shasum pkg-config make python3; do command -v "$tool" > /dev/null || die "$tool is required (brew install cmake ninja pkgconf)"; done

FORCE=0
for option in "$@"; do
    case "$option" in
        --force) FORCE=1 ;;
        --clean) rm -rf "${WORK:?}" ;;
        *) die "unknown option: $option" ;;
    esac
done
CURRENT="$({ cat "${BASH_SOURCE[0]}" "$BRIDGE"/* "$GATE"/gate* "$ROOT/Linux/include/indium_linux.h"; xcodebuild -version; } | shasum -a 256 | cut -d' ' -f1)"
if [[ $FORCE == 0 && -d "$OUT" && "$(cat "$WORK/fingerprint" 2> /dev/null)" == "$CURRENT" ]]; then
    echo "IndiumMedia.xcframework is up to date"
    exit 0
fi

# --- sources ---------------------------------------------------------------------------
mkdir -p "$CACHE" "$SRC" "$WORK/tmp"
export TMPDIR="$WORK/tmp/"
for source in "${SOURCES[@]}"; do
    read -r name archive sha url <<< "$source"
    if [[ ! -f "$CACHE/$archive" ]]; then
        log "Downloading $archive"
        curl -fsSL --retry 3 -o "$CACHE/$archive.part" "$url"
        mv "$CACHE/$archive.part" "$CACHE/$archive"
    fi
    [[ "$(shasum -a 256 "$CACHE/$archive" | cut -d' ' -f1)" == "$sha" ]] || die "$archive is not the file it should be"
    # What is changed in it belongs to it.
    [[ "$name" != ffmpeg ]] || sha="$sha $(shasum -a 256 "$BRIDGE/change.py" | cut -d' ' -f1)"
    if [[ "$(cat "$SRC/$name/.done" 2> /dev/null)" != "$sha" ]]; then
        rm -rf "${SRC:?}/$name"
        mkdir -p "$SRC/$name"
        tar -xf "$CACHE/$archive" -C "$SRC/$name" --strip-components 1
        [[ "$name" != ffmpeg ]] || python3 -I "$BRIDGE/change.py" "$SRC/ffmpeg"
        rm -f "$WORK"/*/"$name.done"
        [[ "$name" != ffmpeg ]] || rm -f "$WORK"/*/configure.done
        echo "$sha" > "$SRC/$name/.done"
    fi
done
# Only what is new, so that make has nothing to do when nothing changed.
fresh() { cmp -s "$1" "$2" || cp "$1" "$2"; }
fresh "$BRIDGE/http.c" "$SRC/ffmpeg/libavformat/http.c"
fresh "$BRIDGE/indium.c" "$SRC/ffmpeg/libavformat/indium.c"

# Not one of these may be left: each has a function of ours in its place.
BANNED='open|openat|fopen|opendir|mkdir|rename|renameat|link|linkat|symlink|unlink|unlinkat|rmdir|mkstemp|mkostemp|shm_open|connect|accept|sendto|sendmsg|recvfrom|recvmsg|getaddrinfo|gethostbyname|fork|posix_spawn|posix_spawnp|execve|execvp|system|popen|exit|signal|sigaction|pthread_create'

# --- one framework per platform --------------------------------------------------------
build() { # name, sdk, target triple, FFmpeg's flag for the oldest system, cmake arguments
    local name="$1" sdk="$2" triple="$3" oldest="$4"
    shift 4
    local build="$WORK/$name" prefix="$WORK/$name/prefix" sysroot cc cxx
    sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    cc="$(xcrun --sdk "$sdk" -f clang)" cxx="$(xcrun --sdk "$sdk" -f clang++)"
    # The last: the libraries name their files in their messages, and where this Mac keeps them is nobody's business.
    local map="-ffile-prefix-map=$WORK/="
    local flags="-target $triple -isysroot $sysroot $map"
    mkdir -p "$prefix/lib/pkgconfig"
    step() { # name, folder, command: once, unless it failed
        [[ -f "$build/$1.done" ]] && return
        log "$name: $1"
        mkdir -p "$2"
        (cd "$2" && eval "$3") > "$build/$1.log" 2>&1 || { grep -iE 'error' "$build/$1.log" | head -20; tail -5 "$build/$1.log"; die "$1 failed for $name: $build/$1.log"; }
        touch "$build/$1.done"
    }
    step opus "$build/opus" "cmake -S '$SRC/opus' -B . -GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 '-DCMAKE_OSX_SYSROOT=$sysroot' $* '-DCMAKE_INSTALL_PREFIX=$prefix' \
        -DCMAKE_INSTALL_LIBDIR=lib '-DCMAKE_C_FLAGS=$map' -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DBUILD_SHARED_LIBS=OFF && ninja install"
    step lame "$build/lame" "CC='$cc' CFLAGS='-O2 $flags' LDFLAGS='$flags' '$SRC/lame/configure' --host=aarch64-apple-darwin '--prefix=$prefix' --disable-shared --enable-static --disable-frontend --disable-decoder \
        --disable-dependency-tracking && make -j$JOBS && make install"
    # The target only names the processor; what the system is comes with the flags. Nothing asks the processor what it can
    # do, so what the oldest iPhone with iOS 17 lacks (A12) stays out.
    step vpx "$build/vpx" "CC='$cc' CXX='$cxx' AR=ar LD='$cc' STRIP=strip AS='$cc -c' LDFLAGS='$flags' '$SRC/vpx/configure' --target=arm64-linux-gcc '--prefix=$prefix' '--extra-cflags=$flags' '--extra-cxxflags=$flags' \
        --disable-runtime-cpu-detect --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-shared --enable-static --enable-pic --disable-webm-io --disable-libyuv \
        --enable-vp8 --enable-vp9 --enable-vp9-highbitdepth && python3 -I '$BRIDGE/unpath.py' vpx_config.c '$WORK/' '$sysroot' && make -j$JOBS && make install"
    # The system's own, which has no .pc file of its own.
    printf 'Name: libxml\nDescription: libxml2\nVersion: 2.9.13\nLibs: -lxml2\nCflags: -I%s/usr/include/libxml2\n' "$sysroot" > "$prefix/lib/pkgconfig/libxml-2.0.pc"
    local cross=()
    [[ "$sdk" == macosx ]] || cross=(--enable-cross-compile)
    step configure "$build/ffmpeg" "PKG_CONFIG_LIBDIR='$prefix/lib/pkgconfig' '$SRC/ffmpeg/configure' --prefix='$prefix' ${cross[*]-} --target-os=darwin --arch=arm64 --cc='$cc' --cxx='$cxx' --objcc='$cc' '--host-cc=xcrun --sdk macosx clang' '--sysroot=$sysroot' \
        --extra-cflags='$oldest $map -I$prefix/include -I$BRIDGE' --extra-ldflags='$oldest -L$prefix/lib' --pkg-config=pkg-config --pkg-config-flags=--static \
        --disable-everything --disable-autodetect --disable-shared --enable-static --enable-pic --disable-doc --disable-debug --disable-ffplay --enable-indev=lavfi --enable-small \
        --enable-pthreads --enable-zlib --enable-bzlib --enable-iconv --enable-libxml2 --enable-videotoolbox --enable-audiotoolbox --enable-libvpx --enable-libopus --enable-libmp3lame \
        --enable-parsers --enable-bsfs --enable-demuxer='$DEMUXERS' --enable-muxer='$MUXERS' --enable-decoder='$DECODERS' --enable-encoder='$ENCODERS' --enable-hwaccel='$HWACCELS' \
        --enable-protocol='$PROTOCOLS' --enable-filter='$FILTERS' || { tail -40 ffbuild/config.log; false; }"
    grep -q '^#define FFMPEG_LICENSE "LGPL' "$build/ffmpeg/config.h" || die "FFmpeg is not under the LGPL"
    # It also says how it was configured, with the paths.
    python3 -I "$BRIDGE/unpath.py" "$build/ffmpeg/config.h" "$ROOT/" "$sysroot"
    log "$name: ffmpeg"
    # The programs are not linked: `true` stands in for the linker.
    make -C "$build/ffmpeg" -j"$JOBS" LD=true ffmpeg_g ffprobe_g > "$build/ffmpeg.log" 2>&1 || { grep -E 'error|Error' "$build/ffmpeg.log" | head -20; die "ffmpeg failed for $name: $build/ffmpeg.log"; }

    log "$name: IndiumMedia.framework"
    local tools=() copy shared=() own=()
    while IFS= read -r object; do shared+=("$object"); done < <(find "$build/ffmpeg/fftools" -name '*.o' ! -name 'ff*.o' ! -path '*/graph/*' ! -path '*/resources/*' ! -name '*queue.o')
    while IFS= read -r object; do own+=("$object"); done < <(find "$build/ffmpeg/fftools" -name '*.o' ! -name 'ffprobe.o' \( -name 'ff*.o' -o -path '*/graph/*' -o -path '*/resources/*' -o -name '*queue.o' \))
    # Two of ffmpeg, so that a quick job need not wait for a long one.
    for copy in ffmpeg1 ffmpeg2 ffprobe; do
        local objects=("${own[@]}")
        [[ "$copy" == ffprobe ]] && objects=("$build/ffmpeg/fftools/ffprobe.o")
        local home="__TOOL_$copy" part renamed=()
        for part in __data __bss __common; do renamed+=(-rename_section __DATA "$part" "$home" "$part"); done
        # Its names become its own, and its variables get memory of their own.
        xcrun --sdk "$sdk" ld -r -arch arm64 "${renamed[@]}" -exported_symbols_list /dev/null -o "$build/$copy.o" "${objects[@]}" "${shared[@]}"
        tools+=("$build/$copy.o")
    done
    local framework="$build/IndiumMedia.framework" base id=@rpath/IndiumMedia.framework/IndiumMedia plist
    rm -rf "${framework:?}"
    base="$framework" plist="$framework/Info.plist"
    if [[ "$sdk" == macosx ]]; then
        base="$framework/Versions/A" plist="$framework/Versions/A/Resources/Info.plist" id=@rpath/IndiumMedia.framework/Versions/A/IndiumMedia
        mkdir -p "$base/Resources"
    fi
    mkdir -p "$base/Headers" "$base/Modules"
    local source
    for source in mediagate runs; do
        # shellcheck disable=SC2086
        "$cxx" $flags -std=c++17 -Os -I"$SRC/ffmpeg" -I"$build/ffmpeg" -c "$BRIDGE/$source.cpp" -o "$build/$source.o"
    done
    for source in videodevice videocodec videohardware videotoolbox; do
        # shellcheck disable=SC2086
        "$cc" $flags -std=gnu17 -O2 -Wall -Wextra -Wno-deprecated-declarations -I"$ROOT/Linux/include" -I"$SRC/ffmpeg" -I"$build/ffmpeg" -c "$BRIDGE/$source.c" -o "$build/$source.o"
    done
    local exports; exports="$(grep -oE '\bindium_media_[a-z]+\(' "$BRIDGE/indiummedia.h" | tr -d '(' | sort -u)"
    local extra; extra="$(sed -n 's/^EXTRALIBS-[a-z]*=//p' "$build/ffmpeg/ffbuild/config.mak" | tr ' ' '\n' | grep -vE '^$|^-(lm|pthread|lvpx|lopus|lmp3lame)$' | awk '$0=="-framework"{getline n; if(!s[n]++)print "-framework " n; next} !s[$0]++' | tr '\n' ' ')"
    # shellcheck disable=SC2086,SC2046
    "$cxx" $flags -dynamiclib -install_name "$id" -o "$base/IndiumMedia" "$build/mediagate.o" "$build/runs.o" "$build/videodevice.o" "$build/videocodec.o" "$build/videohardware.o" "$build/videotoolbox.o" "${tools[@]}" \
        "$build"/ffmpeg/libavdevice/libavdevice.a "$build"/ffmpeg/libavfilter/libavfilter.a "$build"/ffmpeg/libavformat/libavformat.a "$build"/ffmpeg/libavcodec/libavcodec.a "$build"/ffmpeg/libswscale/libswscale.a \
        "$build"/ffmpeg/libswresample/libswresample.a "$build"/ffmpeg/libavutil/libavutil.a "$prefix"/lib/libvpx.a "$prefix"/lib/libopus.a "$prefix"/lib/libmp3lame.a \
        $(for f in $exports; do printf -- '-Wl,-exported_symbol,_%s ' "$f"; done) -Wl,-dead_strip $extra -liconv
    local left; left="$(xcrun nm -u "$base/IndiumMedia" | awk '{print $1}' | grep -E "^_($BANNED)(\\\$[A-Z0-9]+)?$" || true)"
    [[ -z "$left" ]] || die "calls that do not go through the app in $name: $(echo $left)"
    # The names of the functions, for scripts/trace-crash.py.
    mkdir -p "$ROOT/Vendor/symbols/$name" && cp "$base/IndiumMedia" "$ROOT/Vendor/symbols/$name/"
    strip -x "$base/IndiumMedia"
    cp "$BRIDGE/indiummedia.h" "$base/Headers/"
    cp "$BRIDGE/module.modulemap" "$base/Modules/"
    local platform=MacOSX minimum="<key>LSMinimumSystemVersion</key><string>$MACOS_MIN</string>"
    [[ "$sdk" == iphoneos ]] && platform=iPhoneOS
    [[ "$sdk" == iphonesimulator ]] && platform=iPhoneSimulator
    [[ "$sdk" == macosx ]] || minimum="<key>MinimumOSVersion</key><string>$IOS_MIN</string>"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>IndiumMedia</string>
<key>CFBundleIdentifier</key><string>org.hujk.indium.media</string>
<key>CFBundleName</key><string>IndiumMedia</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>$FFMPEG_VERSION</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
$minimum
</dict></plist>
PLIST
    if [[ "$sdk" == macosx ]]; then
        ln -s A "$framework/Versions/Current"
        local item
        for item in IndiumMedia Headers Modules Resources; do ln -s "Versions/Current/$item" "$framework/$item"; done
    fi
    codesign --force --sign - "$framework" 2> /dev/null
    printf '%s: %s KB\n' "$name" "$(($(stat -f %z "$base/IndiumMedia") / 1024))"
}

build macos macosx "arm64-apple-macos$MACOS_MIN" "-mmacosx-version-min=$MACOS_MIN" "-DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOS_MIN"
[[ "${ONLY_MACOS:-}" == 1 ]] && exit 0
build ios iphoneos "arm64-apple-ios$IOS_MIN" "-miphoneos-version-min=$IOS_MIN" -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN"
build simulator iphonesimulator "arm64-apple-ios$IOS_MIN-simulator" "-mios-simulator-version-min=$IOS_MIN" -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN"

rm -rf "${OUT:?}"
xcodebuild -create-xcframework -framework "$WORK/ios/IndiumMedia.framework" -framework "$WORK/simulator/IndiumMedia.framework" \
    -framework "$WORK/macos/IndiumMedia.framework" -output "$OUT" > /dev/null
echo "$CURRENT" > "$WORK/fingerprint"
log "Built $OUT"
