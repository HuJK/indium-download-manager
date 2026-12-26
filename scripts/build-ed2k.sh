#!/usr/bin/env bash
# Builds njMule's engine (Rust, GPL-3.0-or-later) and the calls the app makes to it (Packages/Ed2kKit) into
# Vendor/Ed2k.xcframework: iOS, the simulator and macOS (for `swift test`), all arm64. Only the full edition has it.
#
# The engine's source is a pinned commit of its repository, changed in one way: a file's own firewall is asked before a
# peer becomes a source of it (Packages/Ed2kKit/patch, which stops when the places are not where they were). Its files
# and connections go through the app without a change: everything is linked into one framework with functions of the
# system's names (Packages/NativeGate/gate_replaces.cpp), and what is left over makes the build fail.
#
# Usage: scripts/build-ed2k.sh [--force]
#   NJMULE_REPO   where the commit is fetched from (default: the project's repository; a local clone works)
#   CARGO         cargo of a toolchain with the targets aarch64-apple-ios and aarch64-apple-darwin. Without
#                 aarch64-apple-ios-sim the simulator gets the iOS code, marked as the simulator's (arm64 is arm64).
set -euo pipefail

NJMULE_COMMIT=d89859d25fc0433bea62067e72302a5c44b07861
NJMULE_REPO="${NJMULE_REPO:-https://github.com/njMule/njMule.git}"
IOS_MIN=17.0
MACOS_MIN=14.0

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIT="$ROOT/Packages/Ed2kKit"
GATE="$ROOT/Packages/NativeGate"
WORK="$ROOT/Vendor/.build-ed2k"
OUT="$ROOT/Vendor/Ed2k.xcframework"
CARGO="${CARGO:-cargo}"
export CARGO_HOME="${CARGO_HOME:-$WORK/cargo}" CARGO_TARGET_DIR="$WORK/target" IPHONEOS_DEPLOYMENT_TARGET=$IOS_MIN MACOSX_DEPLOYMENT_TARGET=$MACOS_MIN
RUSTC_DIR="$(dirname "$(command -v "$CARGO")")"
export PATH="$RUSTC_DIR:$PATH"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '\033[1m==> %s\033[0m\n' "$*"; }

fingerprint() {
    { cat "${BASH_SOURCE[0]}" "$KIT"/rust/Cargo.* "$KIT"/rust/src/* "$KIT"/patch/*.py "$KIT"/patch/task_rules.rs "$KIT"/Bridge/* "$GATE"/gate*; "$CARGO" --version; xcodebuild -version; } | shasum -a 256 | cut -d' ' -f1
}
CURRENT="$(fingerprint)"
if [[ "${1:-}" != --force && -d "$OUT" && "$(cat "$WORK/fingerprint" 2>/dev/null)" == "$CURRENT" ]]; then
    echo "Ed2k.xcframework is up to date"
    exit 0
fi

# --- the engine's source ---------------------------------------------------------------
CRATE="$WORK/crate"
SOURCE="$WORK/njmule.git"
mkdir -p "$WORK"
[[ -d "$SOURCE" ]] || git init -q --bare "$SOURCE"
if ! git -C "$SOURCE" cat-file -e "$NJMULE_COMMIT^{commit}" 2>/dev/null; then
    log "Fetching njMule $NJMULE_COMMIT"
    git -C "$SOURCE" fetch -q --depth 1 "$NJMULE_REPO" "$NJMULE_COMMIT"
fi
rm -rf "${CRATE:?}"
mkdir -p "$CRATE/njmule"
git -C "$SOURCE" archive "$NJMULE_COMMIT" | tar -x -C "$CRATE/njmule"
python3 -I "$KIT/patch/apply.py" "$CRATE/njmule/njmule-engine/src"
cp -R "$KIT/rust/." "$CRATE/"

# --- one framework per platform --------------------------------------------------------
# Not one of these may be left: each has a function of ours in its place.
BANNED='open|openat|fopen|opendir|mkdir|rename|renameat|link|linkat|symlink|unlink|unlinkat|rmdir|connect|accept|sendto|sendmsg|recvfrom|recvmsg|getaddrinfo|gethostbyname|fork|posix_spawn|posix_spawnp|execve|execvp|fclonefileat|clonefile|clonefileat|connectx|nw_connection_create'

build_library() { # target
    log "Compiling for $1"
    (cd "$CRATE" && "$CARGO" build --release --locked --target "$1" 2>"$WORK/$1.log") || { tail -40 "$WORK/$1.log"; die "cargo failed for $1"; }
}

framework() { # name, sdk, clang target, static library
    local name="$1" sdk="$2" target="$3" library="$4" dir="$WORK/$1/Ed2k.framework"
    rm -rf "${WORK:?}/$name"
    mkdir -p "$dir"
    local base="$dir" install=@rpath/Ed2k.framework/Ed2k
    if [[ "$name" == macos ]]; then
        base="$dir/Versions/A"
        install=@rpath/Ed2k.framework/Versions/A/Ed2k
    fi
    mkdir -p "$base/Headers" "$base/Modules"
    xcrun --sdk "$sdk" clang++ -std=c++17 -Os -fvisibility=hidden -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -c "$KIT/Bridge/ed2kgate.cpp" -o "$WORK/$name/gate.o"
    local exports; exports="$(grep -oE '\bedk_[a-z_]+\(' "$KIT/Bridge/ed2kbridge.h" | tr -d '(' | sort -u)"
    local more=(); [[ "$name" == macos ]] && more=(-framework CoreServices)
    # shellcheck disable=SC2046
    xcrun --sdk "$sdk" clang++ -dynamiclib -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" -o "$base/Ed2k" \
        "$WORK/$name/gate.o" "$library" $(for f in $exports; do printf -- '-Wl,-u,_%s -Wl,-exported_symbol,_%s ' "$f" "$f"; done) \
        -Wl,-dead_strip -framework CoreFoundation -framework Security -framework SystemConfiguration -framework Network -framework Foundation ${more[@]+"${more[@]}"} \
        -lresolv -liconv -lobjc -install_name "$install" 2>&1 | grep -v 'warning' || true
    [[ -f "$base/Ed2k" ]] || die "linking failed for $name"
    local left; left="$(xcrun nm -u "$base/Ed2k" | awk '{print $1}' | grep -E "^_($BANNED)(\\\$[A-Z0-9]+)?$" || true)"
    [[ -z "$left" ]] || die "calls that do not go through the app in $name: $(echo $left)"
    # The names of the functions, for scripts/trace-crash.py.
    mkdir -p "$ROOT/Vendor/symbols/$name" && cp "$base/Ed2k" "$ROOT/Vendor/symbols/$name/"
    strip -x "$base/Ed2k"
    cp "$KIT/Bridge/ed2kbridge.h" "$base/Headers/"
    cp "$KIT/Bridge/module.modulemap" "$base/Modules/"
    local plist="$base/Info.plist" min="$IOS_MIN" platform=iPhoneOS
    [[ "$name" == simulator ]] && platform=iPhoneSimulator
    if [[ "$name" == macos ]]; then
        mkdir -p "$base/Resources"
        plist="$base/Resources/Info.plist" min="$MACOS_MIN" platform=MacOSX
        (cd "$dir" && ln -s A Versions/Current && for part in Ed2k Headers Modules Resources; do ln -s "Versions/Current/$part" "$part"; done)
    fi
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Ed2k</string>
<key>CFBundleIdentifier</key><string>org.hujk.indium.ed2k</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>Ed2k</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
<key>MinimumOSVersion</key><string>$min</string>
</dict></plist>
PLIST
    codesign --force --sign - "$dir" 2>/dev/null
}

build_library aarch64-apple-ios
IOS_LIBRARY="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libed2kkit.a"
build_library aarch64-apple-darwin
if [[ -d "$RUSTC_DIR/../lib/rustlib/aarch64-apple-ios-sim" ]]; then
    build_library aarch64-apple-ios-sim
    SIM_LIBRARY="$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libed2kkit.a"
else
    log "Marking the iOS code as the simulator's"
    SIM_LIBRARY="$WORK/sim/libed2kkit.a"
    rm -rf "${WORK:?}/sim" && mkdir -p "$WORK/sim/objects"
    python3 -I "$KIT/patch/mark_simulator.py" "$IOS_LIBRARY" "$SIM_LIBRARY" "$IOS_MIN"
fi
framework ios iphoneos "arm64-apple-ios$IOS_MIN" "$IOS_LIBRARY"
framework simulator iphonesimulator "arm64-apple-ios$IOS_MIN-simulator" "$SIM_LIBRARY"
framework macos macosx "arm64-apple-macos$MACOS_MIN" "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libed2kkit.a"

rm -rf "$OUT"
xcodebuild -create-xcframework -framework "$WORK/ios/Ed2k.framework" -framework "$WORK/simulator/Ed2k.framework" \
    -framework "$WORK/macos/Ed2k.framework" -output "$OUT" >/dev/null
echo "$CURRENT" > "$WORK/fingerprint"
log "Done: $OUT ($(du -sh "$OUT" | cut -f1))"
