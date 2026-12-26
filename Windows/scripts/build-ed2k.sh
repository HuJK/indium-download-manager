#!/usr/bin/env bash
# Builds njMule's engine (Rust, GPL-3.0-or-later) and the calls the app makes to it (Packages/Ed2kKit) for Windows x64 on the Mac, with
# mingw-w64 (Homebrew) and a Rust of rustup's with the target x86_64-pc-windows-gnu: indiumed2k.dll and .lib, in
# Packages/Ed2kKit/Binaries/windows-x64. The same as ../../scripts/build-ed2k.sh makes for Apple's systems, from the same commit with the
# same change; as there, the engine's files and connections go through the app (Packages/NativeGate/gate_replaces_windows.cpp).
#
#   NJMULE_GIT                     a bare clone for the commit (default: Vendor/.build-ed2k/njmule.git), which is fetched when it is not there
#   NJMULE_REPO                    from where (default: the project's repository; a local clone works)
#   CARGO_HOME, RUSTUP_TOOLCHAIN   as usual; CARGO_ARGS: more words for cargo ("--offline")
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}"; work="$scratch/ed2k"
kit="$top/Packages/Ed2kKit"; gate="$top/Packages/NativeGate"; out="$kit/Binaries/windows-x64"; tool=x86_64-w64-mingw32; crate="$work/crate"
git="${NJMULE_GIT:-$top/Vendor/.build-ed2k/njmule.git}"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
commit="$(sed -n 's/^NJMULE_COMMIT=//p' "$top/scripts/build-ed2k.sh")"
mkdir -p "$work" "$out"

# The source is put together again only when something of it is another.
want="$({ echo "$commit"; cat "$kit"/patch/*.py "$kit"/patch/*.rs "$kit"/rust/Cargo.* "$kit"/rust/src/*; } | shasum -a 256 | cut -d' ' -f1)"
if [ "$(cat "$crate/.made-of" 2> /dev/null)" != "$want" ]; then
    # (As in ../../scripts/build-ed2k.sh.)
    [ -d "$git" ] || git init -q --bare "$git"
    git -C "$git" cat-file -e "$commit^{commit}" 2> /dev/null || git -C "$git" fetch -q --depth 1 "${NJMULE_REPO:-https://github.com/njMule/njMule.git}" "$commit"
    rm -rf "${crate:?}"; mkdir -p "$crate/njmule"
    git -C "$git" archive "$commit" | tar -x -C "$crate/njmule"
    python3 -I "$kit/patch/apply.py" "$crate/njmule/njmule-engine/src"
    cp -R "$kit/rust/." "$crate/"
    echo "$want" > "$crate/.made-of"
fi

# (Homebrew's Rust, which may come first in the path, has only the Mac's target.)
export PATH="$HOME/.cargo/bin:$PATH" CARGO_TARGET_DIR="$work/target" CC_x86_64_pc_windows_gnu=$tool-gcc CXX_x86_64_pc_windows_gnu=$tool-g++ AR_x86_64_pc_windows_gnu=$tool-ar CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=$tool-gcc
sysroot="$(cd "$(rustc --print sysroot)" && pwd -P)"
# Paths of this computer stay out of the library.
export RUSTFLAGS="--remap-path-prefix=$top=indium --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$sysroot=rust --remap-path-prefix=$(rustc --print sysroot)=rust --remap-path-prefix=$work=build"
export CFLAGS_x86_64_pc_windows_gnu="-ffile-prefix-map=$scratch/= -ffile-prefix-map=${CARGO_HOME:-$HOME/.cargo}/="
# njMule says it needs a Rust that is a little newer than the one with the Windows library; it uses nothing of it.
# shellcheck disable=SC2086
(cd "$crate" && cargo build --release --locked --ignore-rust-version --target x86_64-pc-windows-gnu ${CARGO_ARGS:-}) > "$work/build.log" 2>&1 || { grep -E '^error' -A6 "$work/build.log" | head -30; die 'cargo'; }

# Each call to the system that the gate has a function for goes there. (What Rust brings along to call the system with is renamed with it, and
# then left aside: the gate has these names already.)
sed -n 's/^REPLACES(\(.*\), \(.*\))$/\1 \2/p' "$gate/gate_replaces_windows.cpp" | awk '{ print $1, $2; print "__imp_" $1, "__imp_" $2 }' > "$work/replaces.txt"
$tool-objcopy --redefine-syms="$work/replaces.txt" "$work/target/x86_64-pc-windows-gnu/release/libed2kkit.a" "$work/libed2kkit.a"
$tool-g++ -std=c++17 -Os -Wall -D_WIN32_WINNT=0x0A00 "-ffile-prefix-map=$top/=" -c "$kit/Bridge/ed2kgate.cpp" -o "$work/gate.o"
names="$(grep -oE '\bedk_[a-z_]+\(' "$kit/Bridge/ed2kbridge.h" | tr -d '(' | sort -u)"
{ echo 'LIBRARY indiumed2k.dll'; echo EXPORTS; for name in $names; do echo "    $name"; done; } > "$work/indiumed2k.def"
# shellcheck disable=SC2046
$tool-g++ -shared -static -s -Wl,--gc-sections -Wl,--exclude-all-symbols -o "$out/indiumed2k.dll" "$work/indiumed2k.def" "$work/gate.o" $(for name in $names; do printf -- '-Wl,-u,%s ' "$name"; done) "$work/libed2kkit.a" \
    -lws2_32 -luserenv -lbcrypt -lntdll -ladvapi32 -lcrypt32 -lole32 -loleaut32 -lsynchronization -lsecur32 -lncrypt -luser32 -liphlpapi -lpsapi -lpdh -lpowrprof -lshell32 -lnetapi32 -lpropsys -lruntimeobject -lmswsock
"${DLLTOOL:-$(brew --prefix llvm)/bin/llvm-dlltool}" -m i386:x86-64 -d "$work/indiumed2k.def" -l "$out/indiumed2k.lib" -D indiumed2k.dll

# Nothing that opens, connects or starts something may be left in what is not ours.
around="$($tool-nm -u "$work/libed2kkit.a" 2> /dev/null | sed -n 's/^ *U //p' | sed 's/^__imp_//' | sort -u | grep -xE '(CreateFile2?[AW]?|CreateFileTransacted[AW]|DeleteFile[AW]|MoveFile(Ex|WithProgress)?[AW]|ReplaceFile[AW]|CopyFile(Ex|2)?[AW]?|CreateDirectory(Ex)?[AW]|RemoveDirectory[AW]|CreateHardLink[AW]|CreateSymbolicLink[AW]|FindFirstFile(Ex)?[AW]|CreateNamedPipe[AW]|NtCreateFile|NtOpenFile|NtCreateNamedPipeFile|SetFileInformationByHandle|connect|accept|WSAConnect(ByName[AW])?|WSAAccept|ConnectEx|AcceptEx|WSASendTo|WSASendMsg|WSARecvFrom|WSAIoctl|sendto|recvfrom|getaddrinfo|GetAddrInfo(Ex)?[AW]|gethostbyname|DnsQuery.*|WinHttp.*|Internet.*|CreateProcess[AW]|CreateProcessAsUser[AW]|ShellExecute(Ex)?[AW]|WinExec|system|_?popen|fopen|_?w?fopen|_?w?open|_w?sopen.*|CreateThread|_beginthreadex)' || true)"
[ -z "$around" ] || die "calls that do not go through the app: $(echo $around)"
leaks="$(strings "$out"/indiumed2k.* | grep -F -e "$HOME" -e "$top" -e "$scratch" -e "$sysroot" | sort -u | head -5 || true)"
[ -z "$leaks" ] || die "paths of this computer are in it:
$leaks"
$tool-objdump -p "$out/indiumed2k.dll" | awk '/DLL Name/ { print $3 }' | grep -v api-ms-win-crt | sort -u | tr '\n' ' '; echo
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
