#!/usr/bin/env bash
# On the Linux build machine: tests what the app asks of the desktop, on buses, a keyring and a screen of its own.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
# In memory, as for test.sh: others use the disk of this machine.
work="$(mktemp -d /dev/shm/indium-desktop.XXXXXX)"; trap 'rm -rf "$work"' EXIT
export HOME="$work/home" XDG_RUNTIME_DIR="$work/run" XDG_CONFIG_HOME="$work/home/.config" XDG_CACHE_HOME="$work/cache" GSETTINGS_BACKEND=memory
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
kit="$INDIUM_ROOT/Desktop/Core/Sources/CIndiumDesktop"
cc -std=gnu17 -g -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=undefined -D_GNU_SOURCE -I "$kit/include" -o "$work/desktop" "$INDIUM_ROOT/LinuxApp/test/desktop.c" "$kit/linux.c" \
    $(pkg-config --cflags --libs gtk+-3.0 libsecret-1 gio-unix-2.0) -lcrypto
export ASAN_OPTIONS=detect_leaks=0
T="$work/desktop"; mkdir "$work/said"
# Each part has a folder and buses of its own, so they run side by side; what they say is shown in order.
part() { # NAME COMMAND...
    local name="$1"; shift
    (mkdir -p "$work/$name"; export XDG_DATA_HOME="$work/$name"; code=0; timeout 30 "$@" > "$work/said/$name" 2>&1 || code=$?; echo $code > "$work/said/$name.code") &
}
keyring='printf "pass" | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1; sleep 0.5'
nobody="env DBUS_SESSION_BUS_ADDRESS=unix:path=/nowhere KEY_IN_FILE=1"
part 1-proxies "$T" proxies
part 2-languages "$T" languages
part 3-folders env WANTED_DOWNLOADS=/home/Downloads "$T" folders
mkdir -p "$work/set"; echo 'XDG_DOWNLOAD_DIR="$HOME/Got"' > "$work/set/user-dirs.dirs"
part 4-folder-set env XDG_CONFIG_HOME="$work/set" WANTED_DOWNLOADS=/home/Got "$T" folders
part 5-keyring bash -c "for step in write read; do dbus-run-session -- bash -c \"\$0; '$T' secrets \$step\" || exit 1; done" "$keyring"
part 6-no-keyring $nobody bash -c "'$T' secrets write && '$T' secrets read && stat -c '  key: %a, %s bytes' \"\$XDG_DATA_HOME/Indium/key\""
part 7-clipboard xvfb-run -a "$T" copies
part 8-desktop dbus-run-session -- bash -c 'export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; "$0" stand-in > "$1" & sleep 0.5; "$0" asks; code=$?; wait; sed "s/^/  /" "$1"; exit $code' "$T" "$work/asked.txt"
part 9-one-program dbus-run-session -- bash -c 'export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; "$0" stand-in > "$1" & sleep 0.5; "$0" runs; code=$?; wait; sed "s/^/  /" "$1"; exit $code' "$T" "$work/noted.txt"
wait
result=0
for said in "$work/said"/*.code; do
    [[ "$(cat "$said")" == 0 ]] || { result=1; echo "FAILED (code $(cat "$said")): $(basename "$said" .code)"; }
    grep -vE 'dconf|dbind|^$' "${said%.code}" || true
done
exit $result
