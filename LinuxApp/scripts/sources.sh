#!/usr/bin/env bash
# On the Linux build machine: whether all is there that the other scripts build from. They fetch nothing themselves.
#   sources.sh         says what is missing or not what it should be
#   sources.sh fetch   gets that, but for the last three: the system's packages, Swift, and the fork of iSH
# In $INDIUM_HOME: downloads/ (archives), kotlin/ (its compiler), home/.cache (Swift packages), screens/lib (the screens' libraries).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
fetch="${1:-}" missing=0
miss() { missing=1; echo "missing: $*"; }
right() { [[ -f "$1" ]] && echo "$2  $1" | sha256sum -c --status -; }
file() { # where to, sha256, address
    right "$1" "$2" && return
    if [[ "$fetch" == fetch ]]; then
        mkdir -p "$(dirname "$1")"
        curl -fsSL --retry 3 --proto '=https' -o "$1.part" "$3" && right "$1.part" "$2" && mv "$1.part" "$1" && { echo "got $(basename "$1")"; return; }
        rm -f "$1.part"
    fi
    miss "$1 ($3)"
}

# The archives, as the scripts that unpack them name them.
{
    cat "$INDIUM_ROOT"/scripts/build-{curl,ffmpeg}.sh "$INDIUM_ROOT/Packages/DMMedia/build-platform.sh" | grep -oE '"[a-z0-9]+ [^ "]+ [0-9a-f]{64} https://[^" ]+"' | tr -d '"'
    eval "$(grep -E '^(LT|BOOST)_(VERSION|SHA256|URL)=' "$INDIUM_ROOT/scripts/libtorrent-source.sh")"
    echo "libtorrent libtorrent-rasterbar-$LT_VERSION.tar.gz $LT_SHA256 $LT_URL"
    echo "boost boost-$BOOST_VERSION-b2-nodocs.tar.xz $BOOST_SHA256 $BOOST_URL"
    sed -nE 's|^archive=".*/([^"/]+)" sha=([0-9a-f]+)$|\1 \2|p' "$INDIUM_ROOT/LinuxApp/scripts/build-xml.sh" | while read -r name sha; do echo "xml $name $sha $(grep -oE "https://[^ ]+/$name" "$INDIUM_ROOT/LinuxApp/scripts/build-xml.sh")"; done
} | sort -u > "$TMPDIR/archives"
[[ "$(wc -l < "$TMPDIR/archives")" -ge 18 ]] || { echo "the scripts name their archives in another way now"; exit 1; }
while read -r _ name sha url; do file "$INDIUM_HOME/downloads/$name" "$sha" "$url"; done < "$TMPDIR/archives"

# Kotlin's compiler (screens.sh).
while read -r sha group name version; do
    file "$INDIUM_HOME/kotlin/$name-$version.jar" "$sha" "https://repo1.maven.org/maven2/$group/$name/$version/$name-$version.jar"
done <<'JARS'
cf97161430683fb9af96dc6a7017ffae1fe8737b80d12eee11f2fe3e76f8ded8 org/jetbrains/kotlin kotlin-compiler-embeddable 2.4.20
e6fc101fd0b8592911de57f96a75b09e0b6158eaccbc71ddd6ca82e05e0386a2 org/jetbrains/kotlin kotlin-compose-compiler-plugin-embeddable 2.4.20
eef72cf8f17e6d98d33e5b7c7e1cab31a1cf5fc34084dd5e563e7b1f3ef53435 org/jetbrains/kotlin kotlin-daemon-embeddable 2.4.20
3277ac102ae17aad10a55abec75ff5696c8d109790396434b496e75087854203 org/jetbrains/kotlin kotlin-reflect 1.6.10
fc5a19df78be445d84e8352e0d01098a6a8181324aa50c6f7bf850338e81e1b4 org/jetbrains/kotlin kotlin-script-runtime 2.4.20
2221ec78c4f8d7367df9a9bd4310c916c5ef70150fb49eeacf238f074f368b52 org/jetbrains/kotlin kotlin-serialization-compiler-plugin-embeddable 2.4.20
2226de463d309d4a5500a481320b3dea515a6981dcae1def531fbc158884e25f org/jetbrains/kotlin kotlin-stdlib 2.4.20
d1d75aa01dffbb4d1c520e67e4c4e7f5f6174718e7cb4632412503f2f0e604fa org/jetbrains/kotlinx kotlinx-coroutines-core-jvm 1.11.0
JARS

# What an AppImage begins with (appimage.sh).
case "$INDIUM_CPU" in
    x64) runtime=x86_64 sha=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
    arm64) runtime=aarch64 sha=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
esac
file "$INDIUM_HOME/downloads/runtime-$runtime" $sha "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-$runtime"

# The screens' libraries: Gradle gets them (GRADLE: which).
[[ -n "$(ls "$INDIUM_HOME"/screens/lib/*.jar 2> /dev/null)" ]] || { [[ "$fetch" == fetch ]] && bash "$INDIUM_ROOT/LinuxApp/scripts/screens.sh" libraries > /dev/null; } || miss "the screens' libraries (screens.sh libraries)"

# The Swift packages: all others need no more than this one.
if [[ -x "$SWIFT_HOME/usr/bin/swift" ]]; then
    resolve() { swift package --package-path "$INDIUM_ROOT/Desktop/Core" --scratch-path "$TMPDIR/resolve" --force-resolved-versions resolve; }
    export -f resolve; rm -rf "$TMPDIR/resolve"
    unshare -n bash -c resolve > /dev/null 2>&1 || { [[ "$fetch" == fetch ]] && resolve > /dev/null 2>&1; } || miss "swift-crypto and swift-asn1 in the cache of $HOME"
    rm -rf "$TMPDIR/resolve"
else miss "Swift in $SWIFT_HOME (SWIFT_HOME)"; fi

[[ -f "$INDIUM_HOME/build/ish/deps/dynarmic/CMakeLists.txt" || "$(uname -m)" != x86_64 && -d "$INDIUM_HOME/build/ish/deps" ]] || miss "the fork of iSH in $INDIUM_HOME/build/ish (build-environment.sh says how it gets there)"

# On Debian and Ubuntu.
packages=(build-essential cmake ninja-build meson pkg-config patch python3 rsync zip unzip curl xz-utils openjdk-21-jdk-headless
    libgtk-3-dev libsecret-1-dev libwebkit2gtk-4.1-dev libssl-dev libsqlite3-dev zlib1g-dev libxext-dev
    gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav ibus-gtk3 fcitx5-frontend-gtk3
    fakeroot dpkg-dev rpm patchelf squashfs-tools imagemagick desktop-file-utils flatpak appstream gnupg
    xvfb xdotool sway grim dbus-daemon gnome-keyring libwayland-dev libxkbcommon-dev)
if command -v dpkg-query > /dev/null; then
    none=(); for package in "${packages[@]}"; do dpkg-query -W -f '${Status}' "$package" 2> /dev/null | grep -q 'ok installed' || none+=("$package"); done
    [[ ${#none[@]} == 0 ]] || miss "packages of the system: ${none[*]}"
fi
[[ $missing == 0 ]] && echo "all is there"
exit $missing
