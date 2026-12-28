# Source this in bash on the Linux build machine. Everything this line writes is in INDIUM_HOME (default: the folder above
# `src`, where this worktree is copied to), home folder included. The Swift toolchain is only read: SWIFT_HOME.
INDIUM_HOME="${INDIUM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
export INDIUM_HOME INDIUM_ROOT="$INDIUM_HOME/src"
# As the names of the packages have it: Indium-VERSION-linux-CPU.
case "$(uname -m)" in x86_64) INDIUM_CPU=x64 ;; aarch64) INDIUM_CPU=arm64 ;; *) echo "not a processor that Indium is made for: $(uname -m)" >&2; exit 1 ;; esac
export INDIUM_CPU
export SWIFT_HOME="${SWIFT_HOME:-$INDIUM_HOME/../swift}"
export HOME="$INDIUM_HOME/home" TMPDIR="$INDIUM_HOME/tmp"
export PATH="$SWIFT_HOME/usr/bin:$PATH"
if [[ -d "$INDIUM_HOME/guests" ]]; then export INDIUM_GUESTS="$INDIUM_HOME/guests"; fi
# The folders of our libraries (build-*.sh), for the packages' manifests, the compiler and what runs. The Linux environment of plug-ins
# (libindium_linux.so, libindium_media.so) has one of its own.
export INDIUM_LIBRARIES="$INDIUM_HOME/media/lib"
if [[ -f "$INDIUM_HOME/runtime/libindium_linux.so" ]]; then INDIUM_LIBRARIES+=":$INDIUM_HOME/runtime"; fi
export INDIUM_FLAGS="-Xcc -I$INDIUM_HOME/media/include -Xlinker -L${INDIUM_LIBRARIES//:/ -Xlinker -L}"
mkdir -p "$HOME" "$TMPDIR" "$INDIUM_HOME/build" "$INDIUM_HOME/logs"
