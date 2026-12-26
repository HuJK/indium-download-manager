#!/usr/bin/env bash
# Builds njMule's engine (Rust, GPL-3.0-or-later) and the calls the app makes to it (../../Packages/Ed2kKit) for Android on the
# Linux build machine: libindiumed2k.so, in $INDIUM_HOME/rust-libraries/arm64-v8a/lib. The commit, what is changed in it and
# what may not be left are the same as for Apple's systems (../../scripts/build-ed2k.sh).
# Usage: build-ed2k.sh
#   NJMULE_REPO   where the commit is fetched from (default: the project's repository; a local clone works)
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
. "$(dirname "${BASH_SOURCE[0]}")/rust.sh"
kit="$INDIUM_ROOT/Packages/Ed2kKit" crate="$WORK/ed2k-crate" source="$WORK/njmule.git"
commit="$(sed -n 's/^NJMULE_COMMIT=//p' "$INDIUM_ROOT/scripts/build-ed2k.sh")" from="${NJMULE_REPO:-https://github.com/njMule/njMule.git}"
[[ -d "$source" ]] || git init -q --bare "$source"
git -C "$source" cat-file -e "$commit^{commit}" 2> /dev/null || git -C "$source" fetch -q --depth 1 "$from" "$commit"
rm -rf "${crate:?}"
mkdir -p "$crate/njmule"
git -C "$source" archive "$commit" | tar -x -C "$crate/njmule"
python3 -I "$kit/patch/apply.py" "$crate/njmule/njmule-engine/src"
cp -R "$kit/rust/." "$crate/"
made="$(rust "$crate" ed2k)"
"$BIN/aarch64-linux-android$API-clang++" -std=c++17 -Os -fPIC -fvisibility=hidden -U_FORTIFY_SOURCE "-ffile-prefix-map=$INDIUM_HOME/=" -c "$kit/Bridge/ed2kgate.cpp" -o "$WORK/ed2kgate.o"
library libindiumed2k "$kit/Bridge/ed2kbridge.h" edk "$WORK/ed2kgate.o" "$made/libed2kkit.a"
# Not one of these may be left: each has a function of ours in its place. Nor may it ask the kernel without any function.
made="$INDIUM_HOME/rust-libraries/arm64-v8a/lib/libindiumed2k.so"
refuse() { rm -f "$made"; echo "$1" >&2; exit 1; }
left="$("$BIN/llvm-nm" -D -u "$made" | awk '{print $2}' | sed 's/@.*//' \
    | grep -E '^(open|openat|fopen|opendir|mkdir|rename|renameat|link|linkat|symlink|unlink|unlinkat|rmdir|connect|accept|accept4|sendto|sendmsg|sendmmsg|recvfrom|recvmsg|recvmmsg|getaddrinfo|gethostbyname|fork|posix_spawn|posix_spawnp|execve|execvp|syscall|__open_2|__openat_2)(64)?$' || true)"
[[ -z "$left" ]] || refuse "calls that do not go through the app: $left"
direct="$("$BIN/llvm-objdump" -d --no-show-raw-insn "$made" | grep -cE '\ssvc\s' || true)"
[[ "$direct" == 0 ]] || refuse "asks the kernel itself in $direct places"
