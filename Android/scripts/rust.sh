# Source this in bash after env-linux.sh: Rust code for Android (build-wasm.sh, build-ed2k.sh). Rust and the crates it fetched
# are in $INDIUM_HOME/rust and $INDIUM_HOME/cargo.
export RUSTUP_HOME="$INDIUM_HOME/rust" CARGO_HOME="$INDIUM_HOME/cargo" RUSTUP_TOOLCHAIN="$RUST_VERSION"
export PATH="$CARGO_HOME/bin:$PATH"
API="${ANDROID_MIN:-29}" BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin" WORK="$INDIUM_HOME/build/rust"
mkdir -p "$WORK"

rust() { # the crate's folder, a name for its output, more words for cargo: prints where the static library's folder is
    local folder="$1" name="$2" target=aarch64-linux-android
    shift 2
    (cd "$folder" && export CARGO_TARGET_DIR="$WORK/$name" "CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=$BIN/aarch64-linux-android$API-clang" \
        "CC_aarch64_linux_android=$BIN/aarch64-linux-android$API-clang" "CXX_aarch64_linux_android=$BIN/aarch64-linux-android$API-clang++" "AR_aarch64_linux_android=$BIN/llvm-ar" \
        "CFLAGS_aarch64_linux_android=-ffile-prefix-map=$INDIUM_HOME/=" RUSTFLAGS="--remap-path-prefix=$INDIUM_HOME/= ${RUST_MORE:-}" \
        && nice cargo build --release --locked --target "$target" "$@" > "$WORK/$name.log" 2>&1) || { grep -E '^error' -A8 "$WORK/$name.log" | head -60; tail -5 "$WORK/$name.log"; return 1; } >&2
    echo "$WORK/$name/$target/release"
}

library() { # its name, the header with the functions to be seen, how they begin, what it is made of
    local name="$1" header="$2" prefix="$3" names
    shift 3
    names="$(grep -oE "\\b${prefix}_[a-z_]+\\(" "$header" | tr -d '(' | sort -u)"
    printf '{ global: %s local: *; };\n' "$(sed 's/$/;/' <<< "$names" | tr '\n' ' ')" > "$WORK/$name.exports"
    mkdir -p "$INDIUM_HOME/rust-libraries/arm64-v8a/lib"
    # shellcheck disable=SC2046
    "$BIN/aarch64-linux-android$API-clang++" -shared -o "$WORK/$name.so" "-Wl,-soname,$name.so" -Wl,-z,defs -Wl,-Bsymbolic -Wl,--gc-sections "-Wl,--version-script=$WORK/$name.exports" -Wl,-z,max-page-size=16384 \
        $(printf -- '-Wl,-u,%s ' $names) "$@" -llog -ldl -lm
    "$BIN/llvm-strip" --strip-unneeded -o "$INDIUM_HOME/rust-libraries/arm64-v8a/lib/$name.so" "$WORK/$name.so"
    printf '%s.so: %s KB\n' "$name" "$(($(stat -c %s "$INDIUM_HOME/rust-libraries/arm64-v8a/lib/$name.so") / 1024))"
}
