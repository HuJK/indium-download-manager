#!/bin/bash
# Builds ./host, which runs WebAssembly plug-ins (Wasmtime behind a C interface), into
# Packages/DMKit/Binaries/IndiumWasm.xcframework: macOS (for DMKit's tests), the iOS simulator and iOS devices, all arm64.
# All of them have the interpreter: iOS lets no app make code while it runs, and the tests are to run what iOS does. On a Mac
# the app may ask for compiled code instead (indium_wasm_translate).
#
#   CARGO     cargo to use (default: from PATH), with the targets aarch64-apple-darwin, -ios and -ios-sim
#   WORK      the build folder (default: ./.build-wasm)
#   SLICES    only these, for a quicker round: "macos ios ios-sim" (the others are taken as they are)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
WORK="${WORK:-$here/.build-wasm}"
CARGO="${CARGO:-cargo}"
SLICES="${SLICES:-macos ios ios-sim}"
out="$repo/Packages/DMKit/Binaries/IndiumWasm.xcframework"
mkdir -p "$WORK"
# Paths of this computer stay out of the library.
export RUSTFLAGS="--cfg pulley_assume_llvm_makes_tail_calls --remap-path-prefix=$repo=indium --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo"
export MACOSX_DEPLOYMENT_TARGET=14.0 IPHONEOS_DEPLOYMENT_TARGET=17.0

target() { case "$1" in macos) echo aarch64-apple-darwin ;; ios) echo aarch64-apple-ios ;; ios-sim) echo aarch64-apple-ios-sim ;; esac; }
for slice in $SLICES; do
    (cd "$here/host" && CARGO_TARGET_DIR="$WORK/$slice" "$CARGO" build --release --locked --features interpreter --target "$(target "$slice")")
done

headers="$WORK/headers"
# In a folder of its own: another library's module map lies next to it.
rm -rf "${headers:?}" && mkdir -p "$headers/CIndiumWasm"
cp "$here/include/indium_wasm.h" "$here/module.modulemap" "$headers/CIndiumWasm/"
# One object with what the interface needs, and only the interface's names to be seen: the app has other libraries.
platform() { case "$1" in macos) echo macos 14.0 ;; ios) echo ios 17.0 ;; ios-sim) echo ios-simulator 17.0 ;; esac; }
grep -oE 'indium_(wasm|net)_[a-z]+\(' "$here/include/indium_wasm.h" | sed 's/^/_/; s/($//' | sort -u > "$WORK/names"
needed=(); while read -r name; do needed+=(-u "$name"); done < "$WORK/names"
libraries=()
for slice in macos ios ios-sim; do
    lib="$WORK/$slice/$(target "$slice")/release/libindium_wasm.a"
    [ -f "$lib" ] || continue
    small="$WORK/$slice/small"
    mkdir -p "$small"
    read -r name version <<< "$(platform "$slice")"
    if [ "$lib" -nt "$small/libIndiumWasm.a" ]; then
        xcrun ld -r -arch arm64 -platform_version "$name" "$version" "$version" "${needed[@]}" -exported_symbols_list "$WORK/names" -o "$small/all.o" "$lib"
        xcrun strip -S -x "$small/all.o"
        rm -f "$small/libIndiumWasm.a"
        xcrun libtool -static -o "$small/libIndiumWasm.a" "$small/all.o"
    fi
    libraries+=(-library "$small/libIndiumWasm.a" -headers "$headers")
done
rm -rf "${out:?}"
xcodebuild -create-xcframework "${libraries[@]}" -output "$out" >/dev/null
