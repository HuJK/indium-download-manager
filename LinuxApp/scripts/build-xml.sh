#!/usr/bin/env bash
# On the Linux build machine: builds libxml2 with only what is used of it, for two: inside libindiumxml.so (../native/xml.c), with which
# the core reads XML, and inside the media core (build-ffmpeg.sh). The system's will not do: newer systems have it under another name
# (libxml2.so.2 has become libxml2.so.16), and what is linked with one does not start with the other.
#
# The archive has to be in $INDIUM_HOME/downloads; nothing is fetched. The result: $INDIUM_HOME/media/lib/libindiumxml.so, and
# $INDIUM_HOME/build/xml/prefix.
# Usage: build-xml.sh [--force]
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
# https://download.gnome.org/sources/libxml2/2.15/libxml2-2.15.4.tar.xz
archive="$INDIUM_HOME/downloads/libxml2-2.15.4.tar.xz" sha=98087fd181d9070724f3fbc65c7377db03038eb92bd882374daff44940138821
work="$INDIUM_HOME/build/xml" out="$INDIUM_HOME/media/lib" bridge="$INDIUM_ROOT/LinuxApp/native/xml.c" header="$INDIUM_ROOT/Packages/DMKit/Sources/CIndiumXML/indium_xml.h"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
current="$({ cat "${BASH_SOURCE[0]}" "$bridge" "$header"; gcc --version; } | sha256sum | cut -d' ' -f1)"
[[ "${1:-}" != --force && "$(cat "$out/xml.fingerprint" 2> /dev/null)" == "$current" ]] && { echo "libindiumxml.so is up to date"; exit; }
[[ -f "$archive" ]] || die "$(basename "$archive") is not in $INDIUM_HOME/downloads"
echo "$sha  $archive" | sha256sum -c --quiet - || die "$(basename "$archive") is not the file it should be"
rm -rf "$work"; mkdir -p "$work/src" "$out"
tar -xf "$archive" -C "$work/src" --strip-components 1 --no-same-owner
off=(); for part in CATALOG DEBUG HTML ISO8859X MODULES OUTPUT PATTERN PROGRAMS PUSH REGEXPS SAX1 TESTS VALID XINCLUDE XPATH; do off+=("-DLIBXML2_WITH_$part=OFF"); done
{ cmake -S "$work/src" -B "$work/build" -GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF \
    "-DCMAKE_C_FLAGS=-ffile-prefix-map=$work/= -U_FORTIFY_SOURCE" "-DCMAKE_INSTALL_PREFIX=$work/prefix" -DCMAKE_INSTALL_LIBDIR=lib "${off[@]}" && ninja -C "$work/build" install; } > "$work/log" 2>&1 \
    || { grep -E 'error|Error' "$work/log" | head -20; die "libxml2 failed: $work/log"; }
gcc -std=gnu17 -Wall -Wextra -Wno-unused-parameter -O2 -fPIC -fvisibility=hidden -shared -s "-ffile-prefix-map=$INDIUM_HOME/=" -o "$out/libindiumxml.so" "$bridge" -I"$work/prefix/include/libxml2" "$work/prefix/lib/libxml2.a" \
    -Wl,-soname,libindiumxml.so -Wl,-z,defs -Wl,--gc-sections -Wl,--exclude-libs,ALL -lm
shown="$(nm -D --defined-only --format=just-symbols "$out/libindiumxml.so" | tr '\n' ' ')"
[[ "$shown" == "indium_xml_read " ]] || die "it shows more than it should: $shown"
echo "$current" > "$out/xml.fingerprint"
echo "libindiumxml.so: $(($(stat -c %s "$out/libindiumxml.so") / 1024)) KB, needs $(objdump -p "$out/libindiumxml.so" | awk '/NEEDED/ {print $2}' | tr '\n' ' ')"
