# Source this in bash on the Linux build machine. Everything is in INDIUM_HOME (default: the folder above `src`, where
# this worktree is copied to), home folder included: the tools' caches and settings stay out of the user's own.
INDIUM_HOME="${INDIUM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
export INDIUM_HOME INDIUM_ROOT="$INDIUM_HOME/src"
export SWIFT_VERSION=6.4.4 NDK_VERSION=30.0.16248370 ANDROID_API=37.2 BUILD_TOOLS=36.0.0 GRADLE_VERSION=9.9.4 RUST_VERSION=1.100.1

export HOME="$INDIUM_HOME/home" TMPDIR="$INDIUM_HOME/tmp"
# The time that OpenSSL and the Linux environment write into themselves: always this one, as for the plug-ins (market-tool),
# whatever the machine has set (F-Droid's: the commit's).
export SOURCE_DATE_EPOCH=315532800
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 JAVA_TOOL_OPTIONS="-Duser.home=$HOME"
export GNUPGHOME="$HOME/.gnupg" GRADLE_USER_HOME="$HOME/.gradle"
export ANDROID_HOME="$INDIUM_HOME/android-sdk" ANDROID_USER_HOME="$HOME/.android"
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$NDK_VERSION"
export SWIFT_SDKS="$INDIUM_HOME/swift-sdks"
# The libraries in other languages. (The packages' manifests look for some of them there.)
INDIUM_LIBRARIES="$(for part in curl media runtime torrent rust-libraries; do printf '%s:' "$INDIUM_HOME/$part/arm64-v8a/lib"; done)"
export INDIUM_LIBRARIES="${INDIUM_LIBRARIES%:}"
LINK=(); for folder in ${INDIUM_LIBRARIES//:/ }; do LINK+=(-Xlinker "-L$folder"); done
export PATH="$INDIUM_HOME/swift/usr/bin:$INDIUM_HOME/gradle/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"

mkdir -p "$HOME" "$TMPDIR" "$ANDROID_USER_HOME" "$SWIFT_SDKS"
mkdir -p -m 700 "$GNUPGHOME"
