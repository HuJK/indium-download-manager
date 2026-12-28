#!/usr/bin/env bash
# Builds Wasm/host (Wasmtime behind a C interface) for Windows on the Mac: indium_wasm.dll and .lib, in
# Packages/DMKit/Binaries/windows-<cpu>. Needs mingw-w64 and a Rust of rustup's with the CPU's target (cpu.sh).
#   CARGO_HOME, RUSTUP_TOOLCHAIN   as usual; CARGO_ARGS: more words for cargo ("--offline")
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
. "$(dirname "$0")/cpu.sh"
work="$scratch/wasm"
out="$top/Packages/DMKit/Binaries/$platform"
mkdir -p "$work" "$out"
# (Homebrew's Rust, which may come first in the path, has only the Mac's target.)
export PATH="$HOME/.cargo/bin:$PATH" CARGO_TARGET_DIR="$work/target"
rust_tools
# Paths of this computer stay out of the library.
sysroot="$(cd "$(rustc --print sysroot)" && pwd -P)"
export RUSTFLAGS="--remap-path-prefix=$top=indium --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$sysroot=rust --remap-path-prefix=$(rustc --print sysroot)=rust --remap-path-prefix=$work=build"
# shellcheck disable=SC2086
(cd "$top/Wasm/host" && cargo build --release --locked --features interpreter --target $rust ${CARGO_ARGS:-})
lib="$work/target/$rust/release/libindium_wasm.a"
names="$(grep -oE 'indium_(wasm|net)_[a-z]+\(' "$top/Wasm/include/indium_wasm.h" | tr -d '(' | sort -u)"
{ echo 'LIBRARY indium_wasm.dll'; echo EXPORTS; for name in $names; do echo "    $name"; done; } > "$work/indium_wasm.def"
# shellcheck disable=SC2046
$tool-gcc -shared -static -s -Wl,--gc-sections -Wl,--exclude-all-symbols -o "$out/indium_wasm.dll" "$work/indium_wasm.def" $(for name in $names; do printf -- '-Wl,-u,%s ' "$name"; done) "$lib" \
    -lws2_32 -luserenv -lbcrypt -lntdll -ladvapi32 -lcrypt32 -lole32 -loleaut32 -lsynchronization -ldbghelp -lsecur32 -lncrypt -luser32
import_library "$work/indium_wasm.def" "$out/indium_wasm.lib" indium_wasm.dll
leaks="$(strings "$out"/indium_wasm.* | grep -F -e "$HOME" -e "$top" -e "$work" -e "$sysroot" | sort -u || true)"
[ -z "$leaks" ] || { echo "paths of this computer are in it:"; echo "$leaks" | head; exit 1; }
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
