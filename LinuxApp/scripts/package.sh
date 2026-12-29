#!/usr/bin/env bash
# On the Linux build machine: makes the program that runs by itself, $INDIUM_HOME/package/indium, and of it a package for Debian and
# Ubuntu and an archive for the others (flatpak.sh makes the Flatpak). The screens (screens.sh) and the libraries (build-curl.sh, build-ffmpeg.sh, build-libtorrent.sh,
# build-xml.sh, build-wasm.sh, build-ed2k.sh) are built before.
#
#     indium/Indium            the program            app/files/, app/lib/, app/native/   its texts and plug-ins, its screens
#     indium/lib/              Swift's libraries and ours      app/web-process/       what WebKit loads
#     indium/*.bundle          files of the Swift packages     runtime/               as much of Java as the screens use
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
out="$INDIUM_HOME/package" to="$INDIUM_HOME/package/indium" log="$INDIUM_HOME/logs/package.txt" screens="$INDIUM_HOME/build/screens"
java="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")"
version="$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"$/\1/p' "$INDIUM_ROOT/project.yml" | head -1)" arch="$(dpkg --print-architecture)"
file_name="Indium-$version-linux-$INDIUM_CPU"
[[ -d "$screens/lib" ]] || { echo "the screens are not built (screens.sh)"; exit 1; }
rm -rf "$out"; mkdir -p "$to/lib" "$to/app"

place="--package-path $INDIUM_ROOT/Desktop/Core --scratch-path $INDIUM_HOME/build/Desktop-release --force-resolved-versions -c release $INDIUM_FLAGS"
if ! { unshare -n swift package $place resolve && swift build $place -Xcc "-I$java/include" -Xcc "-I$java/include/linux" -Xlinker -rpath -Xlinker '$ORIGIN/lib' \
    -Xcc "-ffile-prefix-map=$INDIUM_HOME/=" -Xcxx "-ffile-prefix-map=$INDIUM_HOME/=" -Xswiftc -file-prefix-map -Xswiftc "$INDIUM_HOME/=" --product Indium; } > "$log" 2>&1; then
    grep -E 'error:' "$log" | sort -u | cut -c1-300 | head -20; exit 1
fi
products="$(swift build $place --show-bin-path)"
cp "$products/Indium" "$to/"
cp -r "$products"/*.bundle "$to/"
cp -r "$screens/lib" "$screens/native" "$screens/files" "$to/app/"
mkdir "$to/app/web-process"
cc -std=gnu17 -O2 -fPIC -shared -s -o "$to/app/web-process/libIndiumWebProcess.so" "$INDIUM_ROOT/Packages/DMWebKitGTK/Sources/IndiumWebProcess/process.c" $(pkg-config --cflags --libs webkit2gtk-web-extension-4.1)

# What it needs of Swift's and of ours, and what those need; the rest is the system's.
places=("$SWIFT_HOME/usr/lib/swift/linux" ${INDIUM_LIBRARIES//:/ })
todo=("$to/Indium")
while [[ ${#todo[@]} -gt 0 ]]; do
    file="${todo[0]}"; todo=("${todo[@]:1}")
    while read -r name; do
        [[ ! -e "$to/lib/$name" ]] || continue
        for from in "${places[@]}"; do [[ -f "$from/$name" ]] && { cp -L "$from/$name" "$to/lib/"; todo+=("$to/lib/$name"); break; }; done
    done < <(objdump -p "$file" | awk '/NEEDED/ {print $2}')
done
strip --strip-unneeded "$to/Indium" "$to"/lib/*.so "$to"/app/native/*.so
# Swift has the program look for its libraries where they are on this machine first.
swift_place="$(readlink -f "$SWIFT_HOME")"
python3 -I - "$to/Indium" "$swift_place/usr/lib/swift/linux:" <<'PLACES'
import sys
path, here = sys.argv[1], sys.argv[2].encode()
data, ours = open(path, "rb").read(), b"$ORIGIN:$ORIGIN/lib"
if data.count(here + ours + b"\0") != 1: sys.exit("the places for libraries are not what they were")
open(path, "r+b").write(data.replace(here + ours, ours + b"\0" * len(here)))
PLACES
# Nobody's folders of this machine.
! strings -a "$to/Indium" "$to"/lib/libindium*.so | grep -F -e "$INDIUM_HOME" -e "$swift_place" | sort -u | head -3 | grep . || echo "  (paths of this machine are in it)"

"$java/bin/jlink" --add-modules java.base,java.desktop,java.logging,java.management,java.prefs,jdk.unsupported --strip-debug --no-header-files --no-man-pages --compress zip-6 --output "$to/runtime"
cp -L "$to/runtime/legal/java.base/LICENSE" "$to/app/files/Licenses/openjdk.txt" 2> /dev/null || cp -L /usr/share/doc/openjdk-*-jre-headless/copyright "$to/app/files/Licenses/openjdk.txt"
# (Ubuntu built it.)
said="$(dpkg-query -W -f '${source:Package} ${source:Version}' "$(dpkg-query -S "$java/jmods/java.base.jmod" | cut -d: -f1)")"; read -r source of <<< "$said"
{ echo "OpenJDK, built by Ubuntu of the source package $source, version $of:"; echo "https://launchpad.net/ubuntu/+source/$source/$of"; echo; cat "$to/app/files/Licenses/openjdk.txt"; } > "$TMPDIR/openjdk.txt"; mv "$TMPDIR/openjdk.txt" "$to/app/files/Licenses/openjdk.txt"
# Its own programs are not needed, nor its windows, sound and JPEG (which wants a libjpeg that not every system has).
rm -rf "$to/runtime/bin" "$to"/runtime/lib/{libsplashscreen,libawt_xawt,libjawt,libjsound,libjavajpeg}.so

# For Debian and Ubuntu.
root="$out/deb" share="$out/deb/usr/share"
mkdir -p "$root/usr/lib" "$root/usr/bin" "$share/applications" "$root/DEBIAN"
cp -r "$to" "$root/usr/lib/indium"
ln -s ../lib/indium/Indium "$root/usr/bin/indium"
cp "$INDIUM_ROOT/LinuxApp/desktop/org.hujk.indium.desktop" "$share/applications/"
mkdir -p "$share/metainfo"; python3 -I "$INDIUM_ROOT/LinuxApp/scripts/metainfo.py" "$INDIUM_ROOT" "$version" "$(date -u +%F)" "$share/metainfo/org.hujk.indium.metainfo.xml"
mkdir -p "$share/mime/packages"; cp "$INDIUM_ROOT/LinuxApp/desktop/mime.xml" "$share/mime/packages/org.hujk.indium.xml"
mkdir -p "$root/etc/apparmor.d"; cp "$INDIUM_ROOT/LinuxApp/desktop/apparmor" "$root/etc/apparmor.d/org.hujk.indium"
echo /etc/apparmor.d/org.hujk.indium > "$root/DEBIAN/conffiles"
cat > "$root/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
# (Older systems do not know this kind of profile, and do not need it.)
if [ "$1" = configure ] && command -v apparmor_parser > /dev/null; then apparmor_parser -r -T -W /etc/apparmor.d/org.hujk.indium 2> /dev/null || true; fi
POSTINST
chmod 755 "$root/DEBIAN/postinst"
for size in 48 64 128 256 512; do
    mkdir -p "$share/icons/hicolor/${size}x$size/apps"
    convert "$INDIUM_ROOT/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" -resize "${size}x$size" "$share/icons/hicolor/${size}x$size/apps/org.hujk.indium.png"
done
# Which of the system's packages have what is linked, and those nothing is linked with: the decoders of films.
mkdir -p "$out/debian"; printf 'Source: indium\n\nPackage: indium\nArchitecture: any\n' > "$out/debian/control"
depends="$(cd "$out" && dpkg-shlibdeps -O --ignore-missing-info -l"$to/lib" -l"$to/runtime/lib" -l"$to/runtime/lib/server" "$to/Indium" "$to"/lib/*.so "$to"/app/web-process/*.so "$to"/runtime/lib/*.so "$to"/app/native/*.so 2>> "$log" | sed -n 's/^shlibs:Depends=//p')"
rm -rf "$out/debian"
cat > "$root/DEBIAN/control" <<CONTROL
Package: indium
Version: $version
Architecture: $arch
Maintainer: HuJK <15907444+HuJK@users.noreply.github.com>
Section: net
Priority: optional
Installed-Size: $(du -sk "$root/usr" | cut -f1)
Depends: $depends, gstreamer1.0-plugins-good, gstreamer1.0-libav, glib-networking
Recommends: gnome-keyring | kwalletmanager | keepassxc
Description: Download manager
 Downloads files, streams, torrents and what is on web pages, with plug-ins.
CONTROL
fakeroot dpkg-deb -Zxz --build "$root" "$out/$file_name.deb" > /dev/null
rm -rf "$root"
# For the others: the same folder, with what the desktop needs beside it.
mkdir "$to/bin"; cp "$INDIUM_ROOT/LinuxApp/desktop/start" "$to/bin/indium"
cp "$INDIUM_ROOT/LinuxApp/desktop/org.hujk.indium.desktop" "$to/"
convert "$INDIUM_ROOT/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" -resize 256x256 "$to/org.hujk.indium.png"
tar -C "$out" -I 'xz -T0' -cf "$out/$file_name.tar.xz" indium
du -sh "$to" "$to"/* | sort -h | tail -8; ls -la "$out" | awk 'NR > 3 {print $5, $9}'; echo "needs: $depends"
