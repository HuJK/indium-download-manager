#!/usr/bin/env bash
# Builds ../../Wasm/host (Wasmtime behind a C interface) for Android on the Linux build machine: libindium_wasm.so, in
# $INDIUM_HOME/rust-libraries/arm64-v8a/lib. The crates are fetched by Cargo as Cargo.lock names them.
# Usage: build-wasm.sh
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
. "$(dirname "${BASH_SOURCE[0]}")/rust.sh"
made="$(RUST_MORE='--cfg pulley_assume_llvm_makes_tail_calls' rust "$INDIUM_ROOT/Wasm/host" wasm --features interpreter)"
library libindium_wasm "$INDIUM_ROOT/Wasm/include/indium_wasm.h" 'indium_(wasm|net)' "$made/libindium_wasm.a"
