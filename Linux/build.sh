#!/bin/bash
# Builds the Linux environment's backend (the ish-arm64 fork plus ./bridge) into
# Packages/DMKit/Binaries/IndiumLinux.xcframework: macOS (for DMKit's tests), the iOS simulator
# and iOS devices, all arm64.
#
#   ISH_SRC   the fork's checkout (default: ../../ish-arm64 next to this repo)
#   WORK      the build folder (default: ./.build-linux)
#   MESON     meson to use (default: from PATH)
#   ONLY_MAC  set: only the slice DMKit's tests need, the others as they were built before
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
ISH_SRC="$(cd "${ISH_SRC:-$repo/../ish-arm64}" && pwd)"
WORK="${WORK:-$here/.build-linux}"
MESON="${MESON:-meson}"
out="$repo/Packages/DMKit/Binaries/IndiumLinux.xcframework"
mkdir -p "$WORK"

cross_file() {  # sdk, min-version flag
    local sdk="$1" minflag="$2" path
    path="$(xcrun --sdk "$sdk" --show-sdk-path)"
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
c_args = ['-arch', 'arm64', '$minflag', '-isysroot', '$path']
c_link_args = ['-arch', 'arm64', '$minflag', '-isysroot', '$path']

[properties]
needs_exe_wrapper = true
CROSS
    echo "$WORK/cross-$sdk.txt"
}

build_slice() {  # sdk, min-version flag
    local sdk="$1" minflag="$2" dir="$WORK/$1"
    if [ ! -f "$dir/build.ninja" ]; then
        local args=(-Dguest_arch=arm64 -Ddefault_library=static -Dbuildtype=release -Db_ndebug=false)
        if [ "$sdk" = macosx ]; then
            CFLAGS="$minflag" LDFLAGS="$minflag" "$MESON" setup "$dir" "$ISH_SRC" "${args[@]}"
        else
            CC_FOR_BUILD="env -u SDKROOT xcrun clang" "$MESON" setup "$dir" "$ISH_SRC" --cross-file "$(cross_file "$sdk" "$minflag")" "${args[@]}"
        fi
    fi
    ninja -C "$dir" libish.a libish_emu.a libfakefs.a > "$dir/build.log" || { grep -E -A6 "error:" "$dir/build.log"; return 1; }
    # The bridge gets the flags the fork's own kernel/init.c was compiled with.
    python3 -I - "$dir" "$here"/bridge/*.c <<'PY'
import json, os, shlex, subprocess, sys
build, *sources = sys.argv[1:]
for entry in json.load(open(f"{build}/compile_commands.json")):
    if entry["file"].endswith("kernel/init.c"):
        args = shlex.split(entry["command"])
        break
keep, skip = [], False
for a in args:
    if skip:
        skip = False
        continue
    if a in ("-o", "-c", "-MQ", "-MF"):
        skip = True
        continue
    if a in ("-MD",) or a.endswith("kernel/init.c"):
        continue
    keep.append(a)
for source in sources:
    output = f"{build}/{os.path.basename(source)[:-2]}.o"
    subprocess.run(keep + ["-Wno-unused-parameter", "-c", source, "-o", output], cwd=entry["directory"], check=True)
PY
    xcrun libtool -static -o "$dir/libIndiumLinux.a" "$dir/libish.a" "$dir/libish_emu.a" "$dir/libfakefs.a" "$dir"/ilx_*.o 2>/dev/null
}

build_slice macosx -mmacosx-version-min=14.0
[ -n "${ONLY_MAC:-}" ] || build_slice iphonesimulator -mios-simulator-version-min=17.0
[ -n "${ONLY_MAC:-}" ] || build_slice iphoneos -miphoneos-version-min=17.0

headers="$WORK/headers"
rm -rf "$headers" && mkdir -p "$headers"
cp "$here/include/indium_linux.h" "$here/module.modulemap" "$headers/"
rm -rf "$out"
xcodebuild -create-xcframework \
    -library "$WORK/macosx/libIndiumLinux.a" -headers "$headers" \
    -library "$WORK/iphonesimulator/libIndiumLinux.a" -headers "$headers" \
    -library "$WORK/iphoneos/libIndiumLinux.a" -headers "$headers" \
    -output "$out" >/dev/null
echo "built $out"
