#!/bin/bash
# Builds unpack.wasm, without this computer's folders in it. CARGO: a cargo with the target wasm32-wasip3 (default: from PATH).
set -euo pipefail
cd "$(dirname "$0")"
export RUSTFLAGS="--remap-path-prefix=$PWD=unpack --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo"
"${CARGO:-cargo}" build --release --target wasm32-wasip3
cp "${CARGO_TARGET_DIR:-target}/wasm32-wasip3/release/unpack.wasm" .
