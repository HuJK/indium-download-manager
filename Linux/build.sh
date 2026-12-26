#!/bin/bash
# Builds the Linux environment's library (./meson.build: the ish-arm64 fork with ./bridge).
#
#   build.sh                   Packages/DMKit/Binaries/IndiumLinux.xcframework: macOS (for DMKit's tests), the iOS simulator
#                              and iOS devices, all arm64
#   build.sh PLATFORM [OUT]    a shared library and its header, in the folder OUT, for
#                              linux-arm64, linux-x64      on such a machine or in such a container
#                              android-arm64, windows-x64, windows-arm64   cross-built; the last was never run
#
#   ISH_SRC          the fork's checkout (default: ../../ish-arm64 next to this repo)
#   WORK             the build folder (default: ./.build-linux)
#   MESON            meson to use (default: from PATH)
#   ONLY_MAC         set: only the slice DMKit's tests need, the others as they were built before
# For the other platforms:
#   SQLITE_SRC       a folder with SQLite's amalgamation. For Android and Windows; Linux uses the system's
#   ZLIB_SRC         zlib's sources. For Windows; the others use the system's
#   DYNARMIC_BUILD   what the fork's deps/build-dynarmic.sh made for this platform. For x64
#   ANDROID_NDK_HOME, ANDROID_MIN (default: 29)
#   NO_JIT           set: arm64 without the JIT
#   CC, CXX, AR, LDFLAGS   for Linux and Windows (LDFLAGS: Windows on arm64 only). Windows on arm64 needs a mingw with clang (llvm-mingw with LDFLAGS=-static, or zig)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
platform="${1:-apple}"
ISH_SRC="$(cd "${ISH_SRC:-$repo/../ish-arm64}" && pwd)"
WORK="${WORK:-$here/.build-linux}"
mkdir -p "$WORK" "$here/subprojects"
WORK="$(cd "$WORK" && pwd)"
read -r -a meson <<< "${MESON:-meson}"
[ "$(readlink "$here/subprojects/ish" 2>/dev/null)" = "$ISH_SRC" ] || ln -sfn "$ISH_SRC" "$here/subprojects/ish"

# build FOLDER [OPTION...]: configures it the first time and compiles
build() {
    local dir="$1"; shift
    if [ -f "$dir/build.ninja" ]; then
        "${meson[@]}" configure "$dir" $(printf '%s\n' "$@" | grep '^-D' || true) > /dev/null
    else
        "${meson[@]}" setup "$dir" "$here" "$@" > "$dir.log" 2>&1 || { tail -20 "$dir.log"; return 1; }
    fi
    "${meson[@]}" compile -C "$dir" indium_linux > "$dir.log" 2>&1 || { grep -E -A6 "error:|undefined" "$dir.log" || tail -20 "$dir.log"; return 1; }
}

# ---- Apple ----

slice() {  # name, sdk, version flag
    local dir="$WORK/$1" sdk="$2" flag="$3"
    if [ "$sdk" = macosx ]; then
        # The guest's code is translated where the app asks for it (ISH_JIT); iOS lets no app make code while it runs.
        CFLAGS="$flag" LDFLAGS="$flag" build "$dir" -Dish:jit=true
    else
        local path; path="$(xcrun --sdk "$sdk" --show-sdk-path)"
        cat > "$WORK/cross-$sdk.txt" <<CROSS
[binaries]
c = ['xcrun', '--sdk', '$sdk', 'clang']
ar = ['xcrun', 'ar']
strip = ['xcrun', 'strip']
[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
[built-in options]
c_args = ['-arch', 'arm64', '$flag', '-isysroot', '$path']
c_link_args = ['-arch', 'arm64', '$flag', '-isysroot', '$path']
[properties]
needs_exe_wrapper = true
CROSS
        CC_FOR_BUILD="env -u SDKROOT xcrun clang" build "$dir" --cross-file "$WORK/cross-$sdk.txt"
    fi
    cp "$dir/libindium_linux.a" "$dir/libIndiumLinux.a"
}

apple() {
    local out="$repo/Packages/DMKit/Binaries/IndiumLinux.xcframework" headers="$WORK/headers" libraries=()
    slice macos macosx -mmacosx-version-min=14.0
    [ -n "${ONLY_MAC:-}" ] || slice ios-simulator iphonesimulator -mios-simulator-version-min=17.0
    [ -n "${ONLY_MAC:-}" ] || slice ios iphoneos -miphoneos-version-min=17.0
    mkdir -p "$headers"
    cp "$here/include/indium_linux.h" "$here/module.modulemap" "$headers/"
    for name in macos ios-simulator ios; do libraries+=(-library "$WORK/$name/libIndiumLinux.a" -headers "$headers"); done
    rm -rf "${out:?}"
    xcodebuild -create-xcframework "${libraries[@]}" -output "$out" >/dev/null
    echo "built $out"
}

# ---- The others ----

other() {  # OUT
    local dir="$WORK/$platform" host="" name=libindium_linux.so options=() clang=""
    mkdir -p "$dir-deps"
    case "$platform" in
    linux-*) export CC="${CC:-clang}" CXX="${CXX:-clang++}" ;;
    android-arm64)
        local bin; bin="$(ls -d "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin | head -1)"
        CC="$bin/aarch64-linux-android${ANDROID_MIN:-29}-clang"; CXX="$CC++"; AR="$bin/llvm-ar"
        clang="$bin/clang"     # for the guest's vdso; elsewhere the one on the PATH, with lld
        host="system = 'android'
kernel = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'" ;;
    windows-x64 | windows-arm64)
        local cpu=x86_64 cc=gcc cxx=g++
        [ "$platform" = windows-x64 ] || { cpu=aarch64 cc=clang cxx=clang++; }
        CC="${CC:-$cpu-w64-mingw32-$cc}"; CXX="${CXX:-$cpu-w64-mingw32-$cxx}"; AR="${AR:-$cpu-w64-mingw32-ar}"; name=indium_linux.dll
        host="system = 'windows'
cpu_family = '$cpu'
cpu = '$cpu'" ;;
    *) echo "unknown platform $platform" >&2; exit 2 ;;
    esac
    case "$platform" in
    *-x64) options=(-Dish:engine=dynarmic -Dish:dynarmic_build="${DYNARMIC_BUILD:?}") ;;
    # On arm64 the guest's code is translated, too. NO_JIT: only interpreted.
    *) options=(-Dish:jit="$([ -n "${NO_JIT:-}" ] && echo false || echo true)") ;;
    esac
    if [ -n "$host" ]; then
        local deps="$dir-deps" include=("-I${SQLITE_SRC:?}") f
        if [ ! -f "$deps/libsqlite3.a" ]; then
            "$CC" -O2 -fPIC -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION -c "$SQLITE_SRC/sqlite3.c" -o "$deps/sqlite3.o"
            "$AR" rcs "$deps/libsqlite3.a" "$deps/sqlite3.o"
        fi
        if [[ "$platform" = windows-* ]]; then
            include+=("-I${ZLIB_SRC:?}")
            if [ ! -f "$deps/libz.a" ]; then
                for f in adler32 crc32 deflate gzclose gzlib gzread gzwrite inffast inflate inftrees trees zutil; do
                    "$CC" -O2 -w -c "$ZLIB_SRC/$f.c" -o "$deps/z-$f.o"
                done
                "$AR" rcs "$deps/libz.a" "$deps"/z-*.o
            fi
        fi
        # C++ links where dynarmic is in it.
        local link="'-L$deps'"
        # (zig, which needs no -static, takes it to mean no DLL.)
        [ "$platform" != windows-x64 ] || link+=", '-static'"
        [ "$platform" != windows-arm64 ] || [ -z "${LDFLAGS:-}" ] || link+="$(printf ", '%s'" ${LDFLAGS})"
        cat > "$dir-cross.txt" <<CROSS
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
${clang:+clang = '$clang'}
[host_machine]
$host
endian = 'little'
[built-in options]
c_args = [$(printf "'%s', " "${include[@]}")]
c_link_args = [$link]
cpp_link_args = [$link]
[properties]
needs_exe_wrapper = true
CROSS
        options+=(--cross-file "$dir-cross.txt")
    fi
    build "$dir" "${options[@]}"
    mkdir -p "$1"
    cp "$dir/$name" "$here/include/indium_linux.h" "$1/"
    [ ! -f "$dir/$name.a" ] || cp "$dir/$name.a" "$1/lib$name.a"
    echo "built $1/$name"
}

if [ "$platform" = apple ]; then apple; else other "${2:-$WORK/$platform-out}"; fi
