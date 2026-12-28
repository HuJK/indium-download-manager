#!/usr/bin/env bash
# On the Linux build machine: makes the AppImage of what package.sh made, $INDIUM_HOME/package/Indium-VERSION-linux-CPU.AppImage: one file that
# is started as it is, with WebKitGTK, GStreamer and all they need in it. Of the system it takes the C library (2.39 or newer), the graphics
# drivers and the fonts, and the two programs that confine web pages, if it has them; else those that are in it.
#
# It needs patchelf, mksquashfs, and what an AppImage begins with: runtime-x86_64, runtime-aarch64 of
# https://github.com/AppImage/type2-runtime/releases in $INDIUM_HOME/downloads.
#
#     AppRun      starts it                    lib/       libraries of the system that is built on
#     indium/     the program (package.sh)     webkit/    WebKitGTK's helpers       gst/, gio/, gtk/, schemas/   what is loaded by name
#     bin/        bubblewrap, xdg-dbus-proxy
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
out="$INDIUM_HOME/package"; deb="$(ls "$out"/Indium-*.deb)"; file="${deb%.deb}.AppImage"
begins="$INDIUM_HOME/downloads/runtime-$(uname -m)"; [[ -f "$begins" ]] || { echo "$begins is not there"; exit 1; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
app="$work/app" system="/usr/lib/$(gcc -print-multiarch)"
mkdir -p "$app"/{lib,bin,gst,gio,gtk,schemas}
dpkg-deb -x "$deb" "$work/deb"; cp -r "$work/deb/usr/lib/indium" "$app/indium"
cp -r "$system/webkit2gtk-4.1" "$app/webkit"; rm -f "$app/webkit/MiniBrowser"
# What WebKit plays pages' films and sound with.
for one in app audioconvert audiofx audioparsers audiorate audioresample autodetect coreelements flac gio icydemux id3demux interleave isomp4 libav matroska mpg123 \
    ogg opus opusparse playback pulseaudio subparse typefindfunctions videoconvertscale videofilter videoparsersbad videorate volume vorbis vpx wavparse; do cp "$system/gstreamer-1.0/libgst$one.so" "$app/gst/"; done
cp "$(find "$system" /usr/libexec -name gst-plugin-scanner | head -1)" "$app/gst/"
cp /usr/bin/bwrap /usr/bin/xdg-dbus-proxy "$app/bin/"
cp "$system"/gio/modules/lib{giognutls,giolibproxy,giognomeproxy,dconfsettings}.so "$app/gio/"
cp "$system"/gtk-3.0/3.0.0/immodules/im-{wayland,xim,ibus,fcitx5}.so "$app/gtk/" 2> /dev/null || true
[[ -f "$app/gtk/im-ibus.so" && -f "$app/gtk/im-fcitx5.so" ]] || echo "(without ibus-gtk3 and fcitx5-frontend-gtk3 here, it takes input methods only by the system's window protocol)"
# (Where a system has no such settings, the first who asks for them would end the program.)
cp /usr/share/glib-2.0/schemas/org.{gtk.Settings,gnome.desktop,gnome.system}.*.xml "$app/schemas/"; glib-compile-schemas "$app/schemas"

# The libraries, but those that every desktop has and that have to fit its drivers: https://github.com/AppImageCommunity/pkg2appimage/blob/master/excludelist
natives='(x64|x86[-_]64|amd64)'; [[ $INDIUM_CPU == x64 ]] || natives='(arm64|aarch64)'
mkdir "$work/screens"
for archive in "$app"/indium/app/lib/*.jar; do
    unzip -Z1 "$archive" | { grep -iE "$natives.*\.so\$" || true; } | while read -r one; do unzip -qojd "$work/screens" "$archive" "$one"; done
done
stays='^(ld-linux.*|libc|libm|libdl|libpthread|librt|libresolv|libutil|libmvec|libanl|libnss_.*|libstdc\+\+|libgcc_s|libGL|libEGL|libGLX|libGLdispatch|libOpenGL|libGLESv2|libdrm|libgbm|libglapi|libX11|libX11-xcb|libxcb|libwayland-client|libasound|libfontconfig|libfreetype|libharfbuzz|libfribidi|libexpat|libz|libgpg-error|libcom_err|libuuid|libp11-kit|libICE|libSM)\.so'
LD_LIBRARY_PATH="$app/indium/lib:$app/indium/runtime/lib:$app/indium/runtime/lib/server" ldd "$app"/indium/{Indium,lib/*.so,app/web-process/*.so} "$work"/screens/*.so "$app"/webkit/WebKit* "$app"/webkit/injected-bundle/*.so "$app"/bin/* \
    "$app"/{gst,gio,gtk}/* 2> /dev/null | awk '/=> \// {print $3}' | grep "^/\(usr/\)\?lib/" | sort -u > "$work/all"
while read -r one; do grep -qE "$stays" <<< "$(basename "$one")" || cp -Lu "$one" "$app/lib/"; done < "$work/all"
# Each finds the others by itself, so that no variable has to say it, which other programs would get, too.
way() { local to="$1"; shift; patchelf --force-rpath --set-rpath "$to" "$@"; }
chmod -R u+w "$app"
way '$ORIGIN' "$app"/lib/*
way '$ORIGIN/../lib' "$app"/webkit/WebKit* "$app"/{bin,gst,gio,gtk}/*
way '$ORIGIN/../../lib' "$app"/webkit/injected-bundle/*.so
way '$ORIGIN/lib:$ORIGIN/../lib' "$app/indium/Indium"
way '$ORIGIN:$ORIGIN/../../lib' "$app"/indium/lib/*.so
way '$ORIGIN/../../../lib' "$app"/indium/app/web-process/*.so
gcc -std=gnu17 -Wall -Wextra -O2 -fPIC -shared -s "-DWEBKIT_PLACE=\"$system/webkit2gtk-4.1\"" -o "$app/libIndiumPlaces.so" "$INDIUM_ROOT/LinuxApp/native/places.c" $(pkg-config --cflags --libs gio-2.0 gio-unix-2.0)
"$system/libgtk-3-0t64/gtk-query-immodules-3.0" "$app"/gtk/*.so 2> /dev/null | sed "s#$app#@HERE@#" > "$app/gtk/immodules"
install -m 755 "$INDIUM_ROOT/LinuxApp/desktop/AppRun" "$app/AppRun"
cp "$work/deb/usr/share/applications/org.hujk.indium.desktop" "$app/"; cp "$work/deb/usr/share/icons/hicolor/256x256/apps/org.hujk.indium.png" "$app/"; ln -s org.hujk.indium.png "$app/.DirIcon"
mkdir -p "$app/usr/share/metainfo"; cp "$work/deb/usr/share/metainfo/org.hujk.indium.metainfo.xml" "$app/usr/share/metainfo/"

mksquashfs "$app" "$work/image" -root-owned -noappend -no-progress -comp zstd -Xcompression-level 19 -b 1M > "$work/log" 2>&1 || { tail -5 "$work/log"; exit 1; }
cat "$begins" "$work/image" > "$work/whole"; chmod 755 "$work/whole"; mv -f "$work/whole" "$file"
du -sh "$app" "$app"/* | sort -h | tail -5 | sed "s#$app#.#"; ls -la "$file" | awk '{print $5, $9}'
