#!/usr/bin/env bash
# On the Linux build machine: whether the programs that the app starts have anything of the app's open: its connections (they would keep a port, or
# hold up who is at the other end), its files, its Java. PACKAGED as for app.sh. The app downloads over BitTorrent; what it starts: what opens the
# finished film, the processes of a web page, and the trial of a graphics card (which hangs here, so that it can be looked at).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT; mkdir "$work/own" "$work/video"
look="python3 -I '$INDIUM_ROOT/LinuxApp/test/children.py'"
opener='mkdir -p "$HOME/.local/share/applications" "$HOME/.config"; printf "#!/bin/sh\nexec sleep 300\n" > "$HOME/opener"; chmod 755 "$HOME/opener"; printf "[Desktop Entry]\nType=Application\nName=Opener\nExec=%s %%f\nMimeType=video/x-matroska;\n" "$HOME/opener" > "$HOME/.local/share/applications/opener.desktop"; printf "[Default Applications]\nvideo/x-matroska=opener.desktop\n" > "$HOME/.config/mimeapps.list"'
app="$INDIUM_ROOT/LinuxApp/scripts/app.sh"
APP_HOME="$work/own" SEED=tracks.mkv WAYLAND=1 APP_LOG=children timeout 400 bash "$app" "run:$look '$work/own' '$work/seen'" "run:$opener" drawn:300 "mousemove 1004 86 click 1" 1.5 "type MAGNET" 6 "mousemove 846 672 click 1" 24 \
    "mousemove 500 157 click 3" 1.5 "mousemove 533 174 click 1" 4 "mousemove 170 293 click 1" drawn:700 "mousemove 1148 262 click 1" 12 shot:children > "$work/said" 2>&1 &
APP_HOME="$work/video" PLUGINS=1 VIDEO=1 INDIUM_VAAPI_DEVICE=/dev/null INDIUM_VIDEO_FAULT=trial-hang WAYLAND=1 APP_LOG=children-video timeout 400 bash "$app" "run:$look '$work/video' '$work/seen-video'" drawn:300 "mousemove 1004 86 click 1" 1.5 "type mfetch://HOST/any.bin" 4 "mousemove 846 672 click 1" 25 shot:children-video > "$work/said-video" 2>&1 &
wait
touch "$work/seen" "$work/seen-video"; sort -u "$work"/seen* > "$work/all"; result=0
for name in sleep bwrap WebKitNetworkPr WebKitWebProces try-video; do grep -qx "saw $name" "$work/all" || { echo "FAILED  never saw $name"; result=1; }; done
if grep ' has ' "$work/all" > "$work/bad"; then sort "$work/bad" | uniq | head -30 | sed 's/^/FAILED  /'; result=1; fi
[[ $result == 0 ]] && echo "ok      $(grep -c '^saw' "$work/all") programs have nothing of the app's: $(sed -n 's/^saw //p' "$work/all" | tr '\n' ' ')"
exit $result
