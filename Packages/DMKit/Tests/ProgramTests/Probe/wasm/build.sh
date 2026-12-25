#!/bin/bash
# Builds the components. CARGO: a cargo with the targets wasm32-wasip3 and wasm32-wasip2 (default: from PATH).
set -euo pipefail
cd "$(dirname "$0")"
target="${CARGO_TARGET_DIR:-target}"
export RUSTFLAGS="--remap-path-prefix=$PWD=probe --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo"
"${CARGO:-cargo}" build --release --target wasm32-wasip3
cp "$target/wasm32-wasip3/release/probe.wasm" probe-task.wasm
"${CARGO:-cargo}" build --release --target wasm32-wasip3 --features daemon
cp "$target/wasm32-wasip3/release/probe.wasm" probe-daemon.wasm
# The same with WASI 0.2 underneath, for both.
"${CARGO:-cargo}" build --release --target wasm32-wasip2 --features daemon
cp "$target/wasm32-wasip2/release/probe.wasm" probe-two.wasm
