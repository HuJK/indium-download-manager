#!/usr/bin/env bash
# On the Linux build machine: runs the app on a screen of its own (Xvfb; WAYLAND=1: sway without a monitor), does the steps, and leaves pictures in $INDIUM_HOME/shots.
#   app.sh [STEP...]    STEP: a number (seconds to wait), shot:NAME, tree (the X windows), again:WORDS (the program is started once more, with
#                       these words), or words for xdotool ("mousemove 200 300 click 1", "type hello")
#                       drawn:COLOURS[:WxH+X+Y] waits until so many colours are on the screen (or in this part of it), 3 minutes at the most:
#                       better than seconds on a busy machine. The app's window has 300, the test film 5000. If they do not come, what was there
#                       is in shots/<APP_LOG>-not-drawn.png.
# PACKAGED=1: the program of package.sh. PACKAGED=flatpak: that of flatpak.sh, in its sandbox. PACKAGED=/a/program: this one.
# ED2K=NAME: another ed2k user has that film; "type ED2KLINK" writes its link.
# PLUGINS=1: with the plug-ins that the tests of Desktop/App and of this folder have, and the sample that runs in the Linux environment (of
#   guests.sh; its image is fetched): "type mfetch://HOST/any.bin".
# DROP=FILE: it can be dragged from the upper left corner: "mousemove 20 20 mousedown 1", "mousemove 500 400", "mouseup 1".
# INPUT=fcitx5|ibus: with that input method, set to Chewing: "type su3cl3" and "key Return" write two characters. Over GTK's module; on Wayland
#   fcitx5 is reached by the window protocol.
# VIDEO=1: with PLUGINS, the Linux environment's plug-in also encodes and decodes with /dev/video1 and /dev/video0 as it starts, and says in the
#   app's log how many pictures. INDIUM_VAAPI_DEVICE=/dev/null pretends a graphics card, INDIUM_VIDEO_FAULT its bad driver.
# SEED=NAME: a film of films.sh is on BitTorrent; "type MAGNET" writes its link, "again:TORRENT" opens its file.
# APP_HOME keeps the app's data between runs; else it begins empty.
set -euo pipefail
# A film on BitTorrent or ed2k is for this run alone: nobody outside hears of it, and those of other runs would be at the same address.
if [[ -n "${SEED:-}${ED2K:-}" && -z "${NETWORK_OF_ITS_OWN:-}" ]]; then
    exec bash "$(dirname "${BASH_SOURCE[0]}")/alone.sh" "$0" "$@"
fi
# In a Flatpak the folder for a session's files is where it always is: here one of our own, which nobody else sees.
if [[ "${PACKAGED:-}" == flatpak && -z "${RUN_OF_ITS_OWN:-}" ]]; then
    exec env RUN_OF_ITS_OWN=1 unshare -m bash -c 'mount -t tmpfs none /run/user && exec "$@"' "$0" "$0" "$@"
fi
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
work="$(mktemp -d)"; trap '[[ "${PACKAGED:-}" != flatpak ]] || flatpak kill org.hujk.indium 2>/dev/null || true; kill $(jobs -p) 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT
export HOME="$work/home" XDG_RUNTIME_DIR="${RUN_OF_ITS_OWN:+/run/user/$(id -u)}"; : "${XDG_RUNTIME_DIR:=$work/run}"
export GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1
mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$INDIUM_HOME/shots"; chmod 700 "$XDG_RUNTIME_DIR"
export LANG="${APP_LANG:-en_US.UTF-8}" LANGUAGE="${APP_LANGUAGE:-}"
size="${SCREEN:-1280x800}"
if [[ -n "${WAYLAND:-}" ]]; then
    cc -O1 -o "$work/hands" "$INDIUM_ROOT/LinuxApp/test/hands.c" $(pkg-config --cflags --libs wayland-client xkbcommon)
    printf 'output * mode %s\noutput * bg #5b7a99 solid_color\ndefault_border none\ndefault_floating_border none\nfor_window [app_id=".*"] floating enable\nfor_window [title="^drag$"] move absolute position 0 0\nxwayland disable\n' "$size" > "$work/sway"
    unset DISPLAY
    WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman SWAYSOCK="$XDG_RUNTIME_DIR/sway" sway -c "$work/sway" > "$INDIUM_HOME/logs/sway.txt" 2>&1 &
    export SWAYSOCK="$XDG_RUNTIME_DIR/sway" WAYLAND_DISPLAY=wayland-1 XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=sway
    for _ in $(seq 50); do [[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" && -S "$SWAYSOCK" ]] && break; sleep 0.1; done
    mkfifo "$work/hands-do"; "$work/hands" ${size/x/ } < "$work/hands-do" & exec 4> "$work/hands-do"
else
    # (A number of our own: in a network of its own each finds the first one free. And it does not begin anew whenever a picture was taken.)
    Xvfb ":$((100 + $$ % 50000))" -displayfd 3 -noreset -screen 0 "${size}x24" -nolisten tcp 3> "$work/display" > "$INDIUM_HOME/logs/${APP_LOG:-app}-screen.txt" 2>&1 &
    for _ in $(seq 50); do [[ -s "$work/display" ]] && break; sleep 0.1; done
    export DISPLAY=":$(cat "$work/display")"
    xsetroot -solid '#5b7a99' 2>/dev/null || true
    # Without one, keys stay with the first window.
    ! command -v openbox > /dev/null || openbox > "$INDIUM_HOME/logs/openbox.txt" 2>&1 &
fi
[[ -n "${WAYLAND:-}" && -S "$XDG_RUNTIME_DIR/${WAYLAND_DISPLAY:-}" || "${DISPLAY:-}" == :[0-9]* ]] || { echo "no screen"; exit 1; }
picture() { if [[ -n "${WAYLAND:-}" ]]; then grim "$1"; else import -window root "$1"; fi; }
drawn() { # colours, part of the screen
    local end=$((SECONDS + 180)) have=0
    while picture "$work/now.png" 2> /dev/null && have="$(convert "$work/now.png" ${2:+-crop "$2" +repage} -format %k info: 2> /dev/null)"; [[ "${have:-0}" -lt "$1" ]]; do
        kill -0 "$app" 2> /dev/null && [[ $SECONDS -lt $end ]] || {
            echo "not drawn: $have of $1 colours; $(kill -0 "$app" 2> /dev/null && echo "the app runs" || echo "the app has ended")"
            cp "$work/now.png" "$INDIUM_HOME/shots/${APP_LOG:-app}-not-drawn.png" 2> /dev/null || echo "no picture: the screen is gone"
            missed=1; return 0
        }
        sleep 0.5
    done
    sleep 1
}
# xdotool's words that are used here, for both.
act() {
    [[ -n "${WAYLAND:-}" ]] || { xdotool "$@"; return; }
    while [[ $# -gt 0 ]]; do
        case "$1" in
            mousemove) echo "move $2 $3" >&4; sleep 0.05; shift 3 ;;
            click) case "$2" in 4) echo "scroll -1" >&4 ;; 5) echo "scroll 1" >&4 ;; *) echo "down $2" >&4; sleep 0.03; echo "up $2" >&4 ;; esac; sleep 0.05; shift 2 ;;
            mousedown) echo "down $2" >&4; sleep 0.05; shift 2 ;;
            mouseup) echo "up $2" >&4; sleep 0.05; shift 2 ;;
            key) echo "key $2" >&4; sleep 0.05; shift 2 ;;
            type) shift; echo "type $*" >&4; sleep "$(awk "BEGIN { print length(\"$*\") * 0.012 }")"; return ;;
            *) echo "no such step: $1"; return 1 ;;
        esac
    done
}
program="$INDIUM_HOME/build/Desktop/program/Indium"
export INDIUM_WEB_PROCESS="$INDIUM_HOME/build/Desktop/web-process" INDIUM_JAVA="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")" INDIUM_SCREENS="$INDIUM_HOME/build/screens/lib" INDIUM_NATIVE="$INDIUM_HOME/build/screens/native" INDIUM_FILES="$INDIUM_HOME/build/screens/files" INDIUM_OWN="${APP_HOME:-$work/own}"
if [[ "${PACKAGED:-}" == flatpak ]]; then
    export FLATPAK_USER_DIR="${FLATPAK_USER_DIR:-$INDIUM_HOME/flatpak}"
    unset INDIUM_WEB_PROCESS INDIUM_JAVA INDIUM_SCREENS INDIUM_NATIVE INDIUM_FILES
elif [[ -n "${PACKAGED:-}" ]]; then
    # What the user gets: it finds its parts itself.
    program="$PACKAGED"
    [[ "$PACKAGED" == /* ]] || { program="$work/deb/usr/bin/indium"; dpkg-deb -x "$INDIUM_HOME"/package/Indium-*.deb "$work/deb"; }
    unset INDIUM_WEB_PROCESS INDIUM_JAVA INDIUM_SCREENS INDIUM_NATIVE INDIUM_FILES
fi
# "URL" in a step is an address of this server's, "HOST" what follows its "http://"; it also has the films that films.sh makes.
python3 -I "$INDIUM_ROOT/LinuxApp/test/serve.py" 60000000 "$INDIUM_HOME/films" > "$work/served.txt" &
until grep -q port "$work/served.txt" 2>/dev/null; do sleep 0.1; done
url="http://127.0.0.1:$(awk '/^port/ {print $2}' "$work/served.txt")"
if [[ -n "${PLUGINS:-}" ]]; then
    mkdir -p "$INDIUM_OWN/Support/Plugins/local"
    cp -r "$INDIUM_ROOT"/Desktop/App/src/test/plugins/* "$INDIUM_ROOT"/LinuxApp/test/plugins/* "$INDIUM_OWN/Support/Plugins/local/"
    sed -i "s/PORT/${url##*:}/" "$INDIUM_OWN"/Support/Plugins/local/visitor/*.{js,json}
    if [[ -f "$INDIUM_HOME/guests/linux-fetch.zip" ]]; then
        cp -r "$INDIUM_ROOT/Samples/indium-plugin-linux-fetch" "$INDIUM_OWN/Support/Plugins/local/linux-fetch"
        cp "$INDIUM_HOME/guests/linux-fetch.zip" "$INDIUM_OWN/Support/Plugins/local/linux-fetch/overlay.zip"
        [[ -z "${VIDEO:-}" ]] || python3 -I "$INDIUM_ROOT/LinuxApp/test/video.py" "$INDIUM_OWN/Support/Plugins/local/linux-fetch" "$INDIUM_HOME/guests/video"
    fi
fi
if [[ -n "${ED2K:-}" ]]; then
    port=$((20000 + RANDOM % 9000)); mkdir -p "$work/peer/config" "$work/shared"; cp "$INDIUM_HOME/films/$ED2K" "$work/shared/"
    echo "net.tcpPort=$port" > "$work/peer/config/njmule.properties"
    "$INDIUM_HOME/build/peer/peer" --config-dir "$work/peer" --share "$work/shared" > "$INDIUM_HOME/logs/peer.txt" 2>&1 &
    # MD4 of the MD4s of each 9.28 MB; that of the only part is itself.
    md4() { openssl dgst -provider legacy -provider default -md4 -r "$@" | cut -d' ' -f1; }
    split -b 9728000 "$work/shared/$ED2K" "$work/part-"; hash="$(for part in "$work"/part-*; do md4 "$part"; done)"
    [[ "$(wc -l <<< "$hash")" == 1 ]] || hash="$(tr -d '\n' <<< "$hash" | python3 -Ic 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.stdin.read()))' | md4)"
    ed2klink="ed2k://|file|$ED2K|$(stat -c %s "$work/shared/$ED2K")|${hash^^}|/|sources,127.0.0.1:$port|/"
fi
if [[ -n "${SEED:-}" ]]; then
    LD_LIBRARY_PATH="$INDIUM_LIBRARIES" "$INDIUM_HOME"/build/TorrentKit/out/Products/Debug-*/bt-seed "$INDIUM_HOME/films/$SEED" --port 0 --upload-limit 1500 --torrent "$work/$SEED.torrent" > "$work/seed.txt" 2>&1 &
    for _ in $(seq 600); do grep -q '^magnet:' "$work/seed.txt" && break; sleep 0.1; done
    grep -q '^magnet:' "$work/seed.txt" || { echo "nobody has the film: $(tail -1 "$work/seed.txt")"; exit 1; }
    magnet="$(grep '^magnet:' "$work/seed.txt")"
fi
dbus-daemon --session --nofork --print-address=5 5> "$work/bus" 2> /dev/null &
until [[ -s "$work/bus" ]]; do sleep 0.05; done
export DBUS_SESSION_BUS_ADDRESS="$(cat "$work/bus")"
case "${INPUT:-}" in
    fcitx5)
        mkdir -p "$HOME/.config/fcitx5"; printf '[Behavior]\nActiveByDefault=True\n' > "$HOME/.config/fcitx5/config"
        printf '[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=chewing\n[Groups/0/Items/0]\nName=keyboard-us\nLayout=\n[Groups/0/Items/1]\nName=chewing\nLayout=\n[GroupOrder]\n0=Default\n' > "$HOME/.config/fcitx5/profile"
        [[ -n "${WAYLAND:-}" ]] || export GTK_IM_MODULE=fcitx
        fcitx5 > "$INDIUM_HOME/logs/input.txt" 2>&1 & sleep 2 ;;
    ibus) export GTK_IM_MODULE=ibus; ibus-daemon --xim --panel disable > "$INDIUM_HOME/logs/input.txt" 2>&1 & sleep 2; ibus engine chewing || echo "no Chewing for ibus" ;;
esac
start() {
    # (As its desktop file has it: files from outside are handed in.)
    if [[ "${PACKAGED:-}" == flatpak ]]; then flatpak run --user --filesystem="$INDIUM_OWN" --env=INDIUM_HOME="$INDIUM_OWN" --file-forwarding org.hujk.indium @@u "$@" @@; return; fi
    env -u INDIUM_LIBRARIES INDIUM_HOME="$INDIUM_OWN" LD_LIBRARY_PATH="$([[ -n "${PACKAGED:-}" ]] || echo "$INDIUM_LIBRARIES")" "$program" "$@"
}
if [[ -n "${DROP:-}" ]]; then cc -o "$work/drag" "$INDIUM_ROOT/LinuxApp/test/drag.c" $(pkg-config --cflags --libs gtk+-3.0); "$work/drag" "$DROP" 2> /dev/null & fi
start ${APP_OPENS:-} > "$INDIUM_HOME/logs/${APP_LOG:-app}.txt" 2>&1 4>&- & app=$!
for step in "$@"; do
    kill -0 "$app" 2>/dev/null || { echo "the app has ended"; break; }
    case "$step" in
        [0-9]*) [[ "$step" =~ ^[0-9.]+$ ]] && sleep "$step" ;;
        tree) [[ -n "${WAYLAND:-}" ]] && swaymsg -t get_tree -r | python3 -I -c 'import json, sys; show = lambda n, d=0: (print("  " * d, n["type"], n.get("app_id"), n["name"], n["rect"]), [show(c, d + 1) for c in n["nodes"] + n["floating_nodes"]]); show(json.load(sys.stdin))' || python3 -I "$INDIUM_ROOT/LinuxApp/test/xtree.py"; echo ;;
        drawn:*) IFS=: read -r _ colours part <<< "$step"; drawn "$colours" "$part" ;;
        shot:*) picture "$INDIUM_HOME/shots/${step#shot:}.png" ;;
        run:*) bash -c "${step#run:}" & ;; # beside the app, on the same screen
        again:*) word="${step#again:}"; word="${word//TORRENT/$work/${SEED:-}.torrent}"; start ${word//URL/$url} && echo "started again: code $?" ;;
        *ED2KLINK*) act type "$ed2klink" ;;
        *MAGNET*) act type "$magnet" ;;
        *) step="${step//HOST/${url#http://}}"; act ${step//URL/$url} ;;
    esac
done
grep -avE 'dconf|dbind|ALSA|pw.conf|ALSOFT|libEGL|MESA|WebKit wasn|^$' "$INDIUM_HOME/logs/${APP_LOG:-app}.txt" | cut -c1-240 | head -40 || true
exit "${missed:-0}"
