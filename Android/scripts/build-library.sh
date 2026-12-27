#!/usr/bin/env bash
# Builds libIndium.so (../Core) on the Linux build machine and puts it, with the libraries it needs, where the app's build
# looks for them: $INDIUM_HOME/build/app/jniLibs/<abi>.
# Usage: build-library.sh [arm64] [debug|release]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
abi="${1:-arm64}" mode="${2:-debug}"
case "$abi" in arm64) cpu=aarch64 folder=arm64-v8a ;; *) echo "unknown: $abi" >&2; exit 1 ;; esac
options=(--package-path "$INDIUM_ROOT/Android/Core" --scratch-path "$INDIUM_HOME/build/library-$abi" --configuration "$mode"
    --swift-sdks-path "$SWIFT_SDKS" --swift-sdk "swift-$SWIFT_VERSION-RELEASE_android" --triple "$cpu-unknown-linux-android${ANDROID_MIN:-29}"
    --static-swift-stdlib
    # FoundationNetworking's own libcurl, inside of libIndium.so, wants these. Nothing may be left open.
    -Xlinker -lssl -Xlinker -lcrypto -Xlinker -lz -Xlinker --no-undefined
    -Xcc "-I$INDIUM_HOME/curl/$folder/include" "${LINK[@]}")
# Kotlin calls a few functions by their names, and the other libraries find those of files.c instead of the system's. If all
# the others can be called too, nothing that is not used is left out.
exports="$INDIUM_HOME/build/library-$abi.exports"
files="$(sed -nE 's/^CALL [A-Za-z0-9_ ]+[ *]([a-z0-9_]+)\(.*/\1;/p' "$INDIUM_ROOT/Android/Core/Sources/CIndiumAndroid/files.c")"
printf '{ global: Java_*; JNI_OnLoad; %s local: *; };\n' "$(echo $files)" > "$exports"
[[ "$mode" != release ]] || options+=(-Xlinker "--version-script=$exports" -Xlinker --gc-sections -Xlinker -z -Xlinker nostart-stop-gc)
swift build "${options[@]}" --product Indium
products="$(swift build "${options[@]}" --show-bin-path)"
tools="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
out="$INDIUM_HOME/build/app/jniLibs/$folder"
mkdir -p "$out"
for library in "$products/libIndium.so" "$INDIUM_HOME/curl/$folder/lib/libindiumcurl.so" "$INDIUM_HOME/media/$folder/lib/libindiumffmpeg.so" "$INDIUM_HOME/runtime/$folder/lib/"*.so "$INDIUM_HOME/torrent/$folder/lib/libindiumtorrent.so" "$INDIUM_HOME/rust-libraries/$folder/lib/"*.so "$tools/sysroot/usr/lib/$cpu-linux-android/libc++_shared.so"; do
    "$tools/bin/llvm-strip" --strip-unneeded -o "$out/$(basename "$library")" "$library"
done
# Everything else it asks for has to be the system's.
"$tools/bin/llvm-readelf" --dynamic "$out/libIndium.so" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' '
echo
ls -l "$out" | awk 'NR > 1 {print $5, $9}'
