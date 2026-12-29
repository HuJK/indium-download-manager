# In a container of another system (../scripts/elsewhere.sh).
set -uo pipefail # (with it, `grep -q` will not do: what it reads from may end by its going away)
bad=0
wrong() { echo "FAILED  $system: $*"; bad=1; }
right() { [[ $bad != 0 ]] || echo "ok      $system: $*"; }

# Somebody who is not root, as on a desktop: what is installed is not theirs. What they write (logs, pictures) is in a folder of their own.
useradd -m somebody; chmod 755 /root; theirs=/home/somebody/indium; mkdir -p "$theirs"/{logs,shots}
ln -s "$INDIUM_HOME"/{src,films,media,runtime,build,guests} "$theirs/"; chown -R somebody "$theirs"

# It begins itself once more, for this alone, before a graphics card does something for the first time (DMMedia's videoguard.c).
tries() { [[ "$("$2" --try-video "d 30385056 VA-API" 2>&1)" == *"indium:done "* ]] || wrong "$1: it does not try the video hardware"; }

look() { # which package, its program: a web page on Wayland, as root, whom the machine under the container lets confine it; a film on X11, as somebody
    rm -f "$INDIUM_HOME/shots/$system-$1"-*.png
    PACKAGED="$2" WAYLAND=1 APP_LOG="$system-$1-page" timeout 600 bash "$INDIUM_HOME/src/LinuxApp/scripts/app.sh" drawn:300 "mousemove 170 293 click 1" drawn:700 "mousemove 1148 262 click 1" drawn:100:260x24+310+745 2 "shot:$system-$1-page" 6 &
    shown=$!
    bash "$INDIUM_HOME/src/LinuxApp/scripts/alone.sh" runuser -u somebody -- env "INDIUM_HOME=$theirs" "PACKAGED=$2" ED2K=tracks.mkv "APP_LOG=$system-$1-film" timeout 600 bash "$theirs/src/LinuxApp/scripts/app.sh" drawn:300 "mousemove 1004 86 click 1" 2 "type ED2KLINK" 4 "mousemove 846 672 click 1" \
        25 "mousemove 500 157 click 1" drawn:220:300x300+870+120 "mousemove 1159 172 click 1" drawn:5000 "shot:$system-$1-film" &
    plays=$!
    # Whether what runs the web page is confined: once it is drawn. (Before, there is only what confines it.)
    until [[ -f "$INDIUM_HOME/shots/$system-$1-page.png" ]] || ! kill -0 $shown 2> /dev/null; do sleep 0.5; done
    page="$(pgrep -u root -f 'WebKitWebProcess [0-9]' | tail -1)"
    [[ -n "$page" ]] && for kind in mnt net pid; do [[ "$(readlink "/proc/$page/ns/$kind")" != "$(readlink "/proc/self/ns/$kind")" ]] || wrong "$1: its web pages share this system's $kind"; done || wrong "$1: no web page"
    wait $shown || wrong "$1: the web page is not drawn"
    wait $plays || { cp "$theirs"/shots/*-not-drawn.png "$theirs"/logs/"$system-$1"-film*.txt "$INDIUM_HOME/logs/" 2> /dev/null; wrong "$1: the film is not drawn"; }
    ! grep -h 'cannot be installed' "$INDIUM_HOME/logs/$system-$1-page.txt" "$theirs/logs/$system-$1-film.txt" | cut -c1-300 || wrong "$1: its plug-ins"
    cp "$theirs/shots/$system-$1-film.png" "$INDIUM_HOME/shots/"
}

if [[ -f "$appimage" ]]; then
    ! ldconfig -p | grep libwebkit2gtk-4.1 > /dev/null || wrong "WebKitGTK is there already: that is no trial of the AppImage"
    tries appimage "$appimage"
    look appimage "$appimage"
    right "the AppImage was started"
fi
$get "$rpm" > /tmp/said 2>&1 || { tail -20 /tmp/said; wrong "the .rpm is not installed"; exit 1; }
[[ -z "$(rpm -V indium)" ]] || wrong "$(rpm -V indium)"
! ldd /usr/lib/indium/Indium | grep 'not found' || wrong "libraries"
desktop-file-validate /usr/share/applications/org.hujk.indium.desktop || wrong "its desktop file"
for type in x-scheme-handler/{indium,magnet,ed2k} application/x-bittorrent; do XDG_DATA_DIRS=/usr/share gio mime "$type" | grep org.hujk.indium.desktop > /dev/null || wrong "not opened with it: $type"; done
tries rpm /usr/bin/indium
look rpm /usr/bin/indium
with="$(rpm -qa --qf '%{NAME} %{VERSION}\n' | grep -E '^(webkit2gtk4.1|libwebkit2gtk-4_1-0) ')"
$lose indium > /tmp/said 2>&1 || { tail -20 /tmp/said; wrong "it is not removed"; }
! ls -d /usr/lib/indium /usr/bin/indium /usr/share/{applications,metainfo,mime/packages}/org.hujk.indium* 2> /dev/null || wrong "left behind"
right "the .rpm was installed, started and removed; $with"
exit $bad
