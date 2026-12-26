#!/bin/bash
# Builds libcurl for Windows (x64) on the build machine: C:\indium\Vendor\windows-x64\{indiumcurl.dll,indiumcurl.lib,include}. The same
# sources, versions and patches as on iOS (scripts/build-curl.sh, read from there), made ready here.
# Certificates are judged with Windows' own store.
#   CURL_CACHE   where the sources are (default: Vendor/.cache); what is missing is downloaded
#   ZLIB_GIT     a clone of zlib, which Windows does not have; ZLIB is the release that is taken from it
set -euo pipefail
top=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
. "$scratch/machines"
cache=${CURL_CACHE:-$top/Vendor/.cache} src="$scratch/curl-src"
ZLIB=99623ef7097352da7993ba614161fd6a311e046e # v1.4
git -C "${ZLIB_GIT:?a clone of https://github.com/madler/zlib}" cat-file -e "$ZLIB^{commit}"
eval "$(sed -n '/^SOURCES=(/,/^)/p' "$top/scripts/build-curl.sh")"
version=$(sed -n 's/.*curl-impersonate-\([0-9.]*\)\.tar\.gz .*/\1/p' "$top/scripts/build-curl.sh" | head -1)
mkdir -p "$cache" "$src"
for source in "${SOURCES[@]}"; do
    read -r name archive sha url <<< "$source"
    if [ ! -f "$cache/$archive" ]; then curl -fsSL --retry 3 -o "$cache/$archive.part" "$url"; mv "$cache/$archive.part" "$cache/$archive"; fi
    [ "$(shasum -a 256 "$cache/$archive" | cut -d' ' -f1)" = "$sha" ] || { echo "$archive is not the file it should be" >&2; exit 1; }
    [ "$(cat "$src/$name/.done" 2> /dev/null)" != "$sha" ] || continue
    rm -rf "${src:?}/$name"
    mkdir -p "$src/$name"
    tar -xf "$cache/$archive" -C "$src/$name" --strip-components 1
    if [ -f "$src/impersonate/patches/$name.patch" ]; then patch -s -p1 -d "$src/$name" < "$src/impersonate/patches/$name.patch"; fi
    echo "$sha" > "$src/$name/.done"
done
rm -rf "$src/zlib"
mkdir -p "$src/zlib"
git -C "$ZLIB_GIT" archive "$ZLIB" | tar -xf - -C "$src/zlib"
# Every function the headers declare; build-curl.ps1 keeps those the library has.
grep -ohE '\bcurl_[a-z0-9_]+' "$src"/curl/include/curl/{curl,easy,multi,urlapi,options,header,websockets}.h | sort -u > "$src/names.txt"
echo "$version" > "$src/version.txt"
# BoringSSL's own tests are most of it.
COPYFILE_DISABLE=1 tar --no-xattrs -cf "$scratch/curl-src.tar" -C "$src" --exclude '*/fuzz/*' --exclude '*/testdata/*' --exclude '*/wycheproof_testvectors/*' .
scp -q -o BatchMode=yes "$scratch/curl-src.tar" "$WINDOWS:C:/indium/curl-src.tar"
"$top/Windows/scripts/on-windows.sh" build-curl.ps1
