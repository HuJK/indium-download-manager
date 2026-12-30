#!/usr/bin/env bash
# On the Linux build machine: downloads in the app to a disk that is full, and says so only when a file is closed, as a folder on a server does
# (test/late.c). Nothing may count as done that is not all there, and with more room it goes on. PACKAGED as for app.sh.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
fuse="$INDIUM_HOME/build/fuse"; mkdir -p "$fuse"
if [[ ! -d "$fuse/x/usr/include/fuse3" ]]; then (cd "$fuse" && apt-get download libfuse3-dev > /dev/null 2>&1 && dpkg -x libfuse3-dev_*.deb x); fi
cc -O1 -D_GNU_SOURCE -D_FILE_OFFSET_BITS=64 -I"$fuse/x/usr/include/fuse3" -I"$fuse/x/usr/include" -o "$fuse/late" "$INDIUM_ROOT/LinuxApp/test/late.c" "$(ls /usr/lib/*/libfuse3.so.3 | head -1)"
films="$INDIUM_HOME/films"; mkdir -p "$films/bag"
for name in one two three; do [[ -f "$films/bag/$name.bin" ]] || head -c 12000000 /dev/urandom > "$films/bag/$name.bin"; done
all="$(mktemp -d /dev/shm/indium-full.XXXXXX)"; trap 'rm -rf "$all"' EXIT
export app="$INDIUM_ROOT/LinuxApp/scripts/app.sh" fuse INDIUM_HOME
new="mousemove 1004 86 click 1" go="mousemove 846 672 click 1" pick="mousemove 500 157 click 1" resume="mousemove 967 87 click 1"
# What the tasks say, and what is on the disk.
look='run:echo "$1: $(grep -oE "\"state\" ?: ?\"[a-zA-Z]+\"" "$own/Support/tasks.json" | cut -d\" -f4 | sort -u | tr "\n" " ")$(grep -oE "\"error\" ?: ?\"[^\"]+" "$own/Support/tasks.json" | cut -d\" -f4 | sort -u | tr "\n" " ")$(cd "$disk"; find . -name "*.zip" -o -name "*.bin" -o -name "*.m[pk][4v]" | sort | xargs -r -d "\n" stat -c "%n %s" | tr "\n" " ")" >> "$folder/seen"'
run() { # NAME, what of the app's is on that disk ("Downloads" or "." for everything), its room, STEP...
    export name="$1" folder="$all/$1" disk="$all/$1/disk"; export own="$folder/own"; local part="$2" room="$3"; shift 3
    mkdir -p "$disk" "$own/$part"; echo "$room" > "$disk.quota"; export place="$own/$part"
    APP_HOME="$own" APP_LOG="full-$name" unshare -m bash -c '"$fuse/late" "$disk" "$place" 2> "$folder/said" & sleep 0.5; timeout 110 bash "$app" "$@"; umount -l "$place"' "$name" "$@" > "$INDIUM_HOME/logs/full-$name.txt" 2>&1 || true
}
step() { echo "${look//\$1/$1}"; }
# The system thinks that there is room: a server's folder with a limit for each user.
lies() { mkdir -p "$all/$1"; touch "$all/$1/disk.lies"; }
more='run:echo 1000000000 > "$disk.quota"'
# (Where the app's own folder is on that disk, it says that settings can't be saved, at any moment: that takes one click. So the row is picked twice.)
lies http; run http Downloads 12000000 drawn:300 "$new" 1.2 "type http://HOST/film.zip" 2.5 "$go" 13 "$pick" 1 "$(step full)" shot:full-http-1 "$more" 1 "$pick" 1 "$resume" 16 "$(step after)" shot:full-http-2 &
lies torrent; SEED=bag run torrent Downloads 12000000 drawn:300 "$new" 1.2 "type MAGNET" 3.5 "$go" 16 "$pick" 1 "$(step full)" shot:full-torrent-1 "$more" 1 "$pick" 1 "$resume" 32 "$(step after)" shot:full-torrent-2 &
lies whole; run whole . 40000000 drawn:300 "$new" 1.2 "type http://HOST/film.zip" 2.5 "$go" 13 "$pick" 1 "$(step full)" shot:full-whole-1 "$more" 1 "$pick" 1 "$resume" 16 "$(step after)" shot:full-whole-2 &
lies ed2k; ED2K=tracks.mkv run ed2k Downloads 5000000 drawn:300 "$new" 1.2 "type ED2KLINK" 3.5 "$go" 16 "$pick" 1 "$(step full)" shot:full-ed2k-1 "$more" 1 "$pick" 1 "$resume" 24 "$(step after)" shot:full-ed2k-2 &
# A film that is put together: into a folder that is full, and where everything is on that disk.
for one in stream:Downloads:12000000 streams:.:15000000 free:Downloads:1000000000; do IFS=: read -r name part room <<< "$one"
    lies "$name"; run "$name" "$part" "$room" drawn:300 "$new" 1.2 "type http://HOST/live.m3u8" 4 "$go" 22 "$pick" 1 "$(step full)" "shot:full-$name-1" "$more" 1 "$pick" 1 "$resume" 14 "$(step after)" "shot:full-$name-2" & done
# The system knows it, and what takes the room goes by itself.
run room . 100000000 drawn:300 "$new" 1.2 "type http://HOST/film.zip" 2.5 "$go" 1.5 'run:head -c 70000000 /dev/zero > "$disk/other"' 6 "$pick" 1 "$(step full)" shot:full-room-1 'run:rm "$disk/other"' 22 "$(step after)" shot:full-room-2 &
wait
result=0
is() { if [[ "$2" == "$3" ]]; then echo "ok      $1"; else echo "FAILED  $1: $2, not $3"; result=1; fi; }
film="$(python3 -Ic 'import hashlib; b = b"".join(hashlib.sha256(bytes([i])).digest() for i in range(256)) * 16; n = 60_000_000; print(hashlib.sha256((b * (n // len(b) + 1))[:n]).hexdigest())')"
sum() { sha256sum "$1" 2> /dev/null | cut -d' ' -f1; }
for name in http torrent whole room ed2k stream streams free; do
    sed "s/^/        $name, /" "$all/$name/seen" || result=1
    [[ "$name" != free ]] || continue
    grep -qE '^full:.*(Not enough space|No space left)' "$all/$name/seen" || { echo "FAILED  $name: it does not say that there is no room"; result=1; }
    if grep -q '^full:.*completed' "$all/$name/seen"; then echo "FAILED  $name: done, on a full disk"; result=1; fi
done
is "http: all of it is there" "$(sum "$all/http/disk/film.zip")" "$film"
for name in whole room; do is "$name: all of it is there" "$(sum "$(find "$all/$name/disk" -name film.zip | head -1)")" "$film"; done
is "ed2k: all of it is there" "$(sum "$all/ed2k/disk/tracks.mkv")" "$(sum "$films/tracks.mkv")"
# (The same film each time, but for the hour in it.)
size() { stat -c %s "$(find "$all/$1/disk" -name "live*.mp4" | head -1)" 2> /dev/null; }
for name in stream streams; do is "$name: all of the film is there" "$(size "$name")" "$(size free)"; done
for name in one two three; do is "torrent: all of $name.bin is there" "$(sum "$all/torrent/disk/bag/$name.bin")" "$(sum "$films/bag/$name.bin")"; done
exit $result
