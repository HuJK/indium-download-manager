#!/usr/bin/env bash
# On the Mac: builds njMule's engine (Rust, GPL-3.0-or-later) and the calls the app makes to it (Packages/Ed2kKit) for Linux, and has the
# Linux build machine make libindiumed2k.so of it, in $INDIUM_HOME/media/lib there. The same as ../../scripts/build-ed2k.sh makes for
# Apple's systems, from the same commit with the same change; as there, the engine's files and connections go through the app.
#   build-ed2k.sh [x86_64|aarch64]
#   NJMULE_REPO       where the commit is fetched from (default: the project's repository; a local clone works)
#   RUSTUP_TOOLCHAIN  a Rust with rust-src that njMule can be built with (a name of rustup's, or a folder)
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)" cpu="${1:-x86_64}"
. "$(dirname "$0")/rust-linux.sh"
kit="$top/Packages/Ed2kKit" apple="$top/scripts/build-ed2k.sh" crate="$work/ed2k-crate" source="$work/njmule.git"
commit="$(sed -n 's/^NJMULE_COMMIT=//p' "$apple")" from="${NJMULE_REPO:-https://github.com/njMule/njMule.git}"
[[ -d "$source" ]] || git init -q --bare "$source"
git -C "$source" cat-file -e "$commit^{commit}" 2> /dev/null || git -C "$source" fetch -q --depth 1 "$from" "$commit"
rm -rf "${crate:?}"; mkdir -p "$crate/njmule"
git -C "$source" archive "$commit" | tar -x -C "$crate/njmule"
python3 -I "$kit/patch/apply.py" "$crate/njmule/njmule-engine/src"
cp -R "$kit/rust/." "$crate/"
# (Else this crate asks the system without the C library, where no function of ours could be in the way.)
RUST_MORE="--cfg rustix_use_libc" rust "$crate" ed2k

# What the machine has of the sources may be older: the gate goes along.
ssh -o BatchMode=yes "$LINUX" "mkdir -p '$home/build/rust-$cpu/gate/a/b'"
rsync -a "$kit/Bridge/ed2kgate.cpp" "$LINUX:$home/build/rust-$cpu/gate/a/b/"
rsync -a "$top/Packages/NativeGate" "$LINUX:$home/build/rust-$cpu/"
ssh -o BatchMode=yes "$LINUX" "cd '$home/build/rust-$cpu' && sed 's#../../NativeGate/#../../../NativeGate/#' gate/a/b/ed2kgate.cpp > gate/a/b/gate.cpp \
    && g++ -std=c++17 -Os -fPIC -fvisibility=hidden -U_FORTIFY_SOURCE '-ffile-prefix-map=$home/=' -c gate/a/b/gate.cpp -o gate.o"
library libindiumed2k "$work/ed2k/$target/release/libed2kkit.a" "$(grep -oE '\bedk_[a-z_]+\(' "$kit/Bridge/ed2kbridge.h" | tr -d '(' | sort -u)" gate.o
# Not one of these may be left: each has a function of ours in its place.
left="$(ssh -o BatchMode=yes "$LINUX" "nm -D -u '$home/media/lib/libindiumed2k.so'" | awk '{print $2}' | sed 's/@.*//' \
    | grep -E '^(open|openat|fopen|opendir|mkdir|rename|renameat|link|linkat|symlink|unlink|unlinkat|rmdir|connect|accept|accept4|sendto|sendmsg|sendmmsg|recvfrom|recvmsg|recvmmsg|getaddrinfo|gethostbyname|fork|posix_spawn|posix_spawnp|execve|execvp|syscall)(64)?$' || true)"
refuse() { ssh -o BatchMode=yes "$LINUX" "rm '$home/media/lib/libindiumed2k.so'"; echo "$1"; exit 1; }
[[ -z "$left" ]] || refuse "calls that do not go through the app: $left"
direct="$(ssh -o BatchMode=yes "$LINUX" "objdump -d --no-show-raw-insn '$home/media/lib/libindiumed2k.so'" | grep -cE '\s(syscall|svc\s.*)\s*$' || true)"
[[ "$direct" == 0 ]] || refuse "asks the system itself in $direct places"
