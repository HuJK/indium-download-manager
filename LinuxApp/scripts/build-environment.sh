#!/usr/bin/env bash
# On the Linux build machine: builds the Linux environment of plug-ins, libindium_linux.so, from ../../Linux and the fork of iSH, into
# $INDIUM_HOME/runtime. (libindium_media.so beside it is made by ../../Packages/DMMedia/build-platform.sh.)
#
# The fork's sources (deps/dynarmic with them, for x64) have to be in $INDIUM_HOME/build/ish, and Boost's archive in
# $INDIUM_HOME/downloads; nothing is fetched. From the Mac:
#     rsync -a --exclude .git --exclude 'build*/' --include deps/build-dynarmic.sh --exclude deps/linux --exclude app ish-arm64-x64/ HOST:.../build/ish/
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
work="$INDIUM_HOME/build/environment" boost="$INDIUM_HOME/build/boost-headers" dynarmic="$INDIUM_HOME/build/dynarmic" log="$INDIUM_HOME/logs/dynarmic.txt"
export ISH_SRC="$INDIUM_HOME/build/ish" WORK="$work" CC=clang CXX=clang++ LDFLAGS=-fuse-ld=bfd
[[ -d "$ISH_SRC/deps" ]] || { echo "the fork's sources are not in $ISH_SRC"; exit 1; }
platform=linux-arm64
if [[ "$(uname -m)" == x86_64 ]]; then
    platform=linux-x64
    if [[ ! -f "$boost/include/boost/version.hpp" ]]; then
        rm -rf "$boost"; mkdir -p "$boost"/{all,include}
        tar -xf "$INDIUM_HOME"/downloads/boost-*.tar.xz -C "$boost/all" --strip-components 1
        # (That archive has each library's by itself.)
        for part in "$boost"/all/libs/*/include "$boost"/all/libs/*/*/include; do [[ ! -d "$part/boost" ]] || cp -rn "$part/boost" "$boost/include/"; done
        rm -rf "$boost/all"
    fi
    export BOOST_ROOT="$boost" CPLUS_INCLUDE_PATH="$boost/include" DYNARMIC_BUILD="$dynarmic"
    [[ -f "$dynarmic/done" ]] || { bash "$ISH_SRC/deps/build-dynarmic.sh" "$dynarmic" > "$log" 2>&1 && touch "$dynarmic/done"; } || { grep -E 'error|Error' "$log" | head; exit 1; }
fi
rm -rf "$work"; mkdir -p "$work/out"
bash "$INDIUM_ROOT/Linux/build.sh" "$platform" "$work/out"
! strings -a "$work/out/libindium_linux.so" | grep -F "$INDIUM_HOME" | head -3 | grep . || { echo "(paths of this machine are in it)"; exit 1; }
mkdir -p "$INDIUM_HOME/runtime"; install -m 755 "$work/out/libindium_linux.so" "$INDIUM_HOME/runtime/"
