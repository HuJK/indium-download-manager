#!/usr/bin/env bash
# Fetches the sources the other scripts want on the Linux build machine and do not fetch themselves, into INDIUM_HOME: the
# archives in downloads/media and downloads/torrent, SQLite in downloads/sqlite, and the Linux environment's kernel, ish-arm64.
# Which they are is read from where the other platforms have it. Every file is checked, also what is there already.
# Usage: fetch-sources.sh
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env-linux.sh"
DOWNLOADS="$INDIUM_HOME/downloads"
mkdir -p "$DOWNLOADS"/{media,torrent,sqlite}
fetch() { # file, sha256, URL, what has to be done to it
    if [[ ! -f "$DOWNLOADS/$1" ]]; then
        echo "==> $1"
        curl -fsSL --retry 3 --proto '=https' "$3" | ${4:-cat} > "$DOWNLOADS/$1.part"
        mv "$DOWNLOADS/$1.part" "$DOWNLOADS/$1"
    fi
    echo "$2  $DOWNLOADS/$1" | sha256sum -c --quiet -
}

for script in scripts/build-ffmpeg.sh Packages/DMMedia/build-platform.sh; do
    eval "$(sed -n '/^SOURCES=(/,/^)/p' "$INDIUM_ROOT/$script")"
    for source in "${SOURCES[@]}"; do
        read -r _ archive sha url <<< "$source"
        fetch "media/$archive" "$sha" "$url"
    done
done
eval "$(grep -E '^(LT|BOOST|OPENSSL)_(VERSION|SHA256|URL)=' "$INDIUM_ROOT/scripts/libtorrent-source.sh")"
for name in LT BOOST OPENSSL; do
    sha="${name}_SHA256" url="${name}_URL"
    fetch "torrent/$(basename "${!url}")" "${!sha}" "${!url}"
done
# sqlite.org does not have this version. Android does, as SQLite's own script made it; the server sends it in base64.
eval "$(grep -E '^sqlite=' "$INDIUM_ROOT/Windows/scripts/build-linux.sh")"
[[ "$sqlite" == 3.50.6 ]] || { echo "error: where is SQLite $sqlite?" >&2; exit 1; }
sqlite_url=https://android.googlesource.com/platform/external/sqlite/+/ebd1d21b69e9b83f0f49d1b6e7c96083329f3395/dist/sqlite-autoconf-3500600/orig
fetch sqlite/sqlite3.c "$sqlite_c" "$sqlite_url/sqlite3.c?format=TEXT" 'base64 -d'
fetch sqlite/sqlite3.h "$sqlite_h" "$sqlite_url/sqlite3.h?format=TEXT" 'base64 -d'

kernel="$INDIUM_HOME/ish-arm64"
read -r from commit <<< "$(sed -nE 's#.*(https://github.com/iemu-app/ish-arm64) .*commit ([0-9a-f]{40}).*#\1 \2#p' "$INDIUM_ROOT/App/Licenses/ish.txt")"
if [[ ! -e "$kernel" ]]; then
    echo "==> ish-arm64 $commit"
    git init -q "$kernel.part"
    git -C "$kernel.part" fetch -q --depth 1 "$from" "$commit"
    git -C "$kernel.part" -c advice.detachedHead=false checkout -q "$commit"
    mv "$kernel.part" "$kernel"
fi
[[ "$(git -C "$kernel" rev-parse HEAD 2> /dev/null)" == "$commit" && -z "$(git -C "$kernel" status --porcelain)" ]] \
    || { echo "error: $kernel is not ish-arm64 $commit; move it away and run this again" >&2; exit 1; }
