# Source this in bash on the Linux build machine. Everything this line writes is in INDIUM_HOME (default: the folder above
# `src`, where this worktree is copied to), home folder included. The Swift toolchain is only read: SWIFT_HOME.
INDIUM_HOME="${INDIUM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
export INDIUM_HOME INDIUM_ROOT="$INDIUM_HOME/src"
export SWIFT_HOME="${SWIFT_HOME:-$INDIUM_HOME/../swift}"
export HOME="$INDIUM_HOME/home" TMPDIR="$INDIUM_HOME/tmp"
export PATH="$SWIFT_HOME/usr/bin:$PATH"
if [[ -d "$INDIUM_HOME/guests" ]]; then export INDIUM_GUESTS="$INDIUM_HOME/guests"; fi
# The Linux environment of plug-ins (libindium_linux.so, libindium_media.so), if it is there: DMKit's Package.swift.
if [[ -f "$INDIUM_HOME/runtime/libindium_linux.so" ]]; then export INDIUM_RUNTIME="$INDIUM_HOME/runtime"; fi
# Our libraries (build-*.sh), for the packages, the compiler and what runs.
export INDIUM_LIBRARIES="$INDIUM_HOME/media/lib${INDIUM_RUNTIME:+:$INDIUM_RUNTIME}"
export INDIUM_FLAGS="-Xcc -I$INDIUM_HOME/media/include -Xlinker -L${INDIUM_LIBRARIES//:/ -Xlinker -L}"
mkdir -p "$HOME" "$TMPDIR" "$INDIUM_HOME/build" "$INDIUM_HOME/logs"
