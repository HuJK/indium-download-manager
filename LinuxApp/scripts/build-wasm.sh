#!/usr/bin/env bash
# On the Mac: builds Wasm/host (Wasmtime behind a C interface) for Linux, and has the Linux build machine make libindium_wasm.so of it, in
# $INDIUM_HOME/media/lib there. Rust's own library for Linux is built along (build-std), from its source, so nothing but rustup's Rust
# with `rust-src` is needed, and Homebrew's llvm for the C code. The headers it is compiled against are the build machine's.
#   build-wasm.sh [x86_64|aarch64]
#   RUSTUP_TOOLCHAIN   one with rust-src (default: 1.98.0-aarch64-apple-darwin); CARGO_ARGS: more words for cargo ("--offline")
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)" cpu="${1:-x86_64}"
. "$(dirname "$0")/rust-linux.sh"
rust "$top/Wasm/host" wasm --features interpreter
names="$(grep -oE 'indium_(wasm|net)_[a-z]+\(' "$top/Wasm/include/indium_wasm.h" | tr -d '(' | sort -u)"
library libindium_wasm "$work/wasm/$target/release/libindium_wasm.a" "$names"
