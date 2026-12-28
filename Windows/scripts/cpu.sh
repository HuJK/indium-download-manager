# Read by the scripts of this folder that build on the Mac: which Windows is built for, and all that follows from it.
#   INDIUM_CPU               x64 (the default) or arm64
#   INDIUM_WINDOWS_SCRATCH   where everything is made; what is arm64's in its folder "arm64"
#   LLVM_MINGW               for arm64: the folder of llvm-mingw (https://github.com/mstorsjo/llvm-mingw, "ucrt-macos-universal"; Homebrew's
#                            mingw-w64 is for x64 only). Default: the newest in the scratch's folder "tools"
cpu="${INDIUM_CPU:-x64}"; platform="windows-$cpu"
shared="${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}"
case "$cpu" in
x64)
    scratch="$shared"; arch=x86_64; machine=i386:x86-64; rust=x86_64-pc-windows-gnu; go=amd64
    # Windows aligns the stack to 16 bytes, and GCC does not know it: what it keeps there for AVX it moves as if it were 32.
    aligned=-Wa,-muse-unaligned-vector-move cxx_library=-lstdc++ threads='' ;;
arm64)
    scratch="$shared/arm64"; arch=aarch64; machine=arm64; rust=aarch64-pc-windows-gnullvm; go=arm64
    aligned='' cxx_library=-lc++ threads=-lpthread # (which GCC adds by itself)
    LLVM_MINGW="${LLVM_MINGW:-$(find "$shared/tools" -maxdepth 1 -name 'llvm-mingw-*' 2> /dev/null | sort | tail -1 || true)}"
    # (Last: it has a clang without a name for the target, too.)
    export PATH="$PATH:${LLVM_MINGW:-/nowhere}/bin" ;;
*) echo "INDIUM_CPU: x64 or arm64, not $cpu" >&2; exit 1 ;;
esac
tool="$arch-w64-mingw32"
# The names under which cargo and the cc crate look for the tools of a target.
rust_name="$(tr - _ <<< "$rust")"
rust_tools() {
    export "CC_$rust_name=$tool-gcc" "CXX_$rust_name=$tool-g++" "AR_$rust_name=$tool-ar" "CARGO_TARGET_$(tr a-z A-Z <<< "$rust_name")_LINKER=$tool-gcc"
}
# What Microsoft's linker reads for a DLL: list, library, DLL. (GNU's writes the paths of this computer into it.)
import_library() { "${DLLTOOL:-$(brew --prefix llvm)/bin/llvm-dlltool}" -m "$machine" -d "$1" -l "$2" -D "$3"; }
# Whom the tests run on, as ssh and scp are told: for x64 the machine that builds, for arm64 one of that kind (WINDOWS_ARM64=user@host and
# WINDOWS_ARM64_PORT in the file "machines"; WINDOWS_ARM64_WITH: more words for both).
runner() {
    . "$shared/machines"
    runs_with=(-o BatchMode=yes) runs_on="$WINDOWS"
    [ "$cpu" = x64 ] || { runs_on="${WINDOWS_ARM64:-nobody@WINDOWS_ARM64}"; # shellcheck disable=SC2206
        runs_with+=(-o "Port=${WINDOWS_ARM64_PORT:-22}" ${WINDOWS_ARM64_WITH:-}); }
}
