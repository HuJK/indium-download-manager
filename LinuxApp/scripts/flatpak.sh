#!/usr/bin/env bash
# On the Linux build machine: makes the Flatpak of what package.sh made, $INDIUM_HOME/package/Indium-VERSION-linux-CPU.flatpak, and installs it
# in $FLATPAK_USER_DIR (default: $INDIUM_HOME/flatpak), where GNOME's runtime has to be:
#     flatpak --user install flathub org.gnome.Platform//51
# 51 is the last with WebKitGTK 4.1, and is looked after until September 2027.
# This one is for trying: it is not signed and gets no updates. flatpak-source.sh makes of it, and of the other processor's, what is given out.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
export FLATPAK_USER_DIR="${FLATPAK_USER_DIR:-$INDIUM_HOME/flatpak}"
id=org.hujk.indium runtime=org.gnome.Platform branch=51 out="$INDIUM_HOME/package"
deb="$(ls "$out"/Indium-*.deb)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
# (Nothing is compiled: the runtime is enough, without its SDK.)
flatpak build-init "$work/app" "$id" "$runtime" "$runtime" "$branch" > /dev/null
dpkg-deb -x "$deb" "$work/deb"
cp -r "$work"/deb/usr/. "$work/app/files/"
python3 -I "$INDIUM_ROOT/LinuxApp/scripts/appstream.py" "$work/app"
permissions=(
    --share=network --share=ipc --socket=wayland --socket=fallback-x11 --socket=pulseaudio --device=dri
    # Other folders are had from the system's window to pick one.
    --filesystem=xdg-download
    --talk-name=org.freedesktop.secrets --talk-name=org.freedesktop.Notifications --talk-name=org.freedesktop.FileManager1
    # To keep the computer awake, and to go on when it wakes.
    --system-talk-name=org.freedesktop.login1 --talk-name=org.gnome.SessionManager
)
flatpak build-finish "$work/app" --command=indium "${permissions[@]}" > "$work/log" 2>&1 || { cat "$work/log"; exit 1; }
flatpak build-export --disable-sandbox "$work/repo" "$work/app" stable > "$work/log" 2>&1 || { cat "$work/log"; exit 1; }
file="${deb%.deb}.flatpak"; rm -f "$file"
flatpak build-bundle "$work/repo" "$file" "$id" stable --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo
# (The runtime is there. Without --no-deps it asks Flathub for it.)
install() { flatpak --user install -y --noninteractive --no-deps "$@" --bundle "$file" > "$work/log" 2>&1; }
install --reinstall || install || { cat "$work/log"; exit 1; }
ls -la "$file" | awk '{print $5, $9}'; flatpak --user info "$id" | grep -E 'Version|Installed|Runtime|Branch'
