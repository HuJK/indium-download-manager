#!/usr/bin/env bash
# Installs what the port is built with on a Linux x86_64 machine (Ubuntu 24.04, Debian 13), into INDIUM_HOME: Swift, its Android
# SDK, the Android SDK and NDK, Gradle, and Rust. Every download is checked. What is there already is left alone.
#
# Packages of the system it needs: cmake openjdk-21-jdk-headless libcurl4-openssl-dev libxml2-dev zlib1g-dev
# g++ binutils meson ninja-build pkg-config perl make patch unzip bzip2 xz-utils python3 git curl gnupg libncurses6 libedit2, installed by hand
# (`apt-get install --no-install-recommends --no-upgrade`).
#
# Running it accepts the licences of the Android SDK.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"

log() { printf '==> %s\n' "$*"; }
DOWNLOADS="$INDIUM_HOME/downloads"
mkdir -p "$DOWNLOADS"

fetch() { # file, URL, checksum tool, checksum
    [[ -f "$DOWNLOADS/$1" ]] || { log "Downloading $1"; curl -fsSL --compressed --retry 3 -o "$DOWNLOADS/$1.part" "$2"; mv "$DOWNLOADS/$1.part" "$DOWNLOADS/$1"; }
    [[ $# == 2 ]] || echo "$4  $DOWNLOADS/$1" | "$3" -c --quiet -
}

RELEASE="https://download.swift.org/swift-$SWIFT_VERSION-release"
if [[ ! -x "$INDIUM_HOME/swift/usr/bin/swift" ]]; then
    name="swift-$SWIFT_VERSION-RELEASE"
    fetch swift.tar.gz "$RELEASE/ubuntu2404/$name/$name-ubuntu24.04.tar.gz"
    fetch swift.tar.gz.sig "$RELEASE/ubuntu2404/$name/$name-ubuntu24.04.tar.gz.sig"
    fetch swift-keys.asc https://www.swift.org/keys/all-keys.asc
    gpg --batch --quiet --import "$DOWNLOADS/swift-keys.asc"
    gpg --batch --verify "$DOWNLOADS/swift.tar.gz.sig" "$DOWNLOADS/swift.tar.gz"
    log "Unpacking Swift"
    rm -rf "$INDIUM_HOME/swift.part"
    mkdir "$INDIUM_HOME/swift.part"
    tar -xzf "$DOWNLOADS/swift.tar.gz" -C "$INDIUM_HOME/swift.part" --strip-components 1
    mv "$INDIUM_HOME/swift.part" "$INDIUM_HOME/swift"
fi
if ! swift sdk list --swift-sdks-path "$SWIFT_SDKS" | grep -q "swift-$SWIFT_VERSION-RELEASE_android"; then
    fetch "swift-$SWIFT_VERSION-RELEASE_android.artifactbundle.tar.gz" \
        "$RELEASE/android-sdk/swift-$SWIFT_VERSION-RELEASE/swift-$SWIFT_VERSION-RELEASE_android.artifactbundle.tar.gz" \
        sha256sum 02cbb6152920de71709c135d21e4b6797ee136825f834ed68396246f4a20f770
    log "Installing the Swift SDK for Android"
    swift sdk install --swift-sdks-path "$SWIFT_SDKS" "$DOWNLOADS/swift-$SWIFT_VERSION-RELEASE_android.artifactbundle.tar.gz"
fi

if [[ ! -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]]; then
    fetch cmdline-tools.zip https://dl.google.com/android/repository/commandlinetools-linux-17093898_latest.zip \
        sha1sum 004febf4fc1c08a429c3a8bb9811ce5b48c69652
    mkdir -p "$ANDROID_HOME/cmdline-tools"
    unzip -q "$DOWNLOADS/cmdline-tools.zip" -d "$ANDROID_HOME/cmdline-tools"
    mv "$ANDROID_HOME/cmdline-tools/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
fi
if [[ ! -d "$ANDROID_NDK_HOME" || ! -d "$ANDROID_HOME/platforms/android-$ANDROID_API" ]]; then
    log "Installing the Android SDK and NDK"
    android --no-metrics --sdk="$ANDROID_HOME" sdk install --no-downgrade platform-tools "platforms/android-$ANDROID_API" \
        "build-tools/$BUILD_TOOLS" "ndk/$NDK_VERSION" > "$INDIUM_HOME/android-sdk.txt"
fi

if [[ ! -x "$INDIUM_HOME/gradle/bin/gradle" ]]; then
    fetch gradle.zip "https://services.gradle.org/distributions/gradle-$GRADLE_VERSION-bin.zip" \
        sha256sum b2e9488498a2495d12f499d55c9a16fc48b1961ef051d384e13276e333de9f9b
    unzip -q "$DOWNLOADS/gradle.zip" -d "$INDIUM_HOME"
    mv "$INDIUM_HOME/gradle-$GRADLE_VERSION" "$INDIUM_HOME/gradle"
fi

if [[ ! -d "$INDIUM_HOME/rust/toolchains/$RUST_VERSION-x86_64-unknown-linux-gnu" ]]; then
    fetch rustup-init https://static.rust-lang.org/rustup/archive/1.29.4/x86_64-unknown-linux-gnu/rustup-init \
        sha256sum dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13
    chmod +x "$DOWNLOADS/rustup-init"
    log "Installing Rust"
    RUSTUP_HOME="$INDIUM_HOME/rust" CARGO_HOME="$INDIUM_HOME/cargo" "$DOWNLOADS/rustup-init" -y --no-modify-path --profile minimal \
        --default-toolchain "$RUST_VERSION" --target aarch64-linux-android
fi

log "Ready"
swift --version 2>&1 | head -2
swift sdk list --swift-sdks-path "$SWIFT_SDKS"
ls "$ANDROID_HOME" "$ANDROID_HOME/ndk"
gradle --version | grep -E '^(Gradle|Launcher)'
du -sh "$INDIUM_HOME"
