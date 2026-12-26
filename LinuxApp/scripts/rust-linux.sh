# Source this in bash on the Mac: Rust code for Linux ($cpu), without a Rust that has Linux's library (build-wasm.sh, build-ed2k.sh).
scratch="${INDIUM_LINUX_SCRATCH:-/Volumes/DATA/scratch/indium-linux}"
. "$scratch/machines"
target="$cpu-unknown-linux-gnu" work="$scratch/build/rust" headers="$scratch/sysroot-$cpu" llvm="$(brew --prefix llvm)/bin" home="${INDIUM_LINUX_HOME:-/root/indium/linux}"
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.98.0-aarch64-apple-darwin}" PATH="$HOME/.cargo/bin:$PATH"
# Only a nightly Rust may be asked to build its own library; this says that we know.
export RUSTC_BOOTSTRAP=1
mkdir -p "$work" "$headers/usr"
[[ -d "$headers/usr/include" ]] || rsync -a --copy-unsafe-links --exclude 'c++' --include '*/' --include '*.h' --exclude '*' --prune-empty-dirs "$LINUX:/usr/include/" "$headers/usr/include/"

rust() { # the crate's folder, a name for its output, more words for cargo
    local folder="$1" name="$2" sysroot upper lower
    shift 2
    sysroot="$(cd "$(rustc --print sysroot)" && pwd -P)" lower="${target//-/_}" upper="$(tr a-z- A-Z_ <<< "$target")"
    export CARGO_TARGET_DIR="$work/$name"
    export "CC_$lower=$llvm/clang" "CXX_$lower=$llvm/clang++" "AR_$lower=$llvm/llvm-ar" "CARGO_TARGET_${upper}_LINKER=$llvm/clang"
    export "CFLAGS_$lower=--target=$cpu-linux-gnu --sysroot=$headers -isystem $headers/usr/include/$cpu-linux-gnu -fPIC -ffile-prefix-map=$HOME/=" "CXXFLAGS_$lower=--target=$cpu-linux-gnu --sysroot=$headers -isystem $headers/usr/include/$cpu-linux-gnu -fPIC"
    # Paths of this computer stay out of the library.
    export RUSTFLAGS="--remap-path-prefix=$top=indium --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$sysroot=rust --remap-path-prefix=$(rustc --print sysroot)=rust --remap-path-prefix=$scratch=build -C relocation-model=pic ${RUST_MORE:-}"
    # shellcheck disable=SC2086
    (cd "$folder" && nice cargo build -Z build-std=std,panic_unwind --release --locked --target "$target" "$@" ${CARGO_ARGS:-})
}

library() { # its name, the static library, the names to be seen, more words for the linker
    local name="$1" archive="$2" names="$3"
    shift 3
    ssh -o BatchMode=yes "$LINUX" "mkdir -p '$home/build/rust-$cpu' '$home/media/lib'"
    { echo "{ global: $(sed 's/$/;/' <<< "$names" | tr '\n' ' ') local: *; };"; } | ssh -o BatchMode=yes "$LINUX" "cat > '$home/build/rust-$cpu/$name.exports'"
    rsync -a "$archive" "$LINUX:$home/build/rust-$cpu/"
    # shellcheck disable=SC2046
    ssh -o BatchMode=yes "$LINUX" "cd '$home/build/rust-$cpu' && g++ -shared -s -o $name.so -Wl,-soname,$name.so -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections -Wl,--version-script=$name.exports $(printf -- '-Wl,-u,%s ' $names) \
        $(basename "$archive") $* -static-libstdc++ -static-libgcc -lpthread -ldl -lm && ! strings -a $name.so | grep -F -m3 -e '$HOME' -e '$scratch' && install -m 755 $name.so '$home/media/lib/' && ls -la '$home/media/lib/$name.so'"
}
