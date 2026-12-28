#!/usr/bin/env bash
# On the Linux build machine: makes the package for Fedora and openSUSE of what package.sh made, $INDIUM_HOME/package/Indium-VERSION-linux-CPU.rpm.
# It needs rpmbuild (Debian, Ubuntu: rpm).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
out="$INDIUM_HOME/package"; deb="$(ls "$out"/Indium-*.deb)"; version="$(dpkg-deb -f "$deb" Version)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
dpkg-deb -x "$deb" "$work/root"
# (AppArmor is Ubuntu's, and nothing here needs a name for it.)
mkdir "$work/files"; cp -r "$work/root/usr" "$work/files/"

# What it needs of the system, by the names of the libraries, which are the same everywhere: not by the versions of what is in them, which some
# systems do not say. Only of the C library, whose version says whether it runs at all.
app="$work/files/usr/lib/indium"
find "$app" -name '*.so*' -type f -printf '%f\n' | sort -u > "$work/own"
natives='(x64|x86[-_]64|amd64)'; [[ $INDIUM_CPU == x64 ]] || natives='(arm64|aarch64)'
mkdir "$work/screens"
for archive in "$app"/app/lib/*.jar; do
    unzip -Z1 "$archive" | { grep -iE "$natives.*\.so\$" || true; } | while read -r one; do unzip -qojd "$work/screens" "$archive" "$one"; done
done
objects=("$app/Indium" "$app"/lib/*.so "$app"/app/web-process/*.so "$app"/runtime/lib/*.so "$app"/runtime/lib/server/*.so "$work"/screens/*.so)
needs="$(objdump -p "${objects[@]}" | awk '/NEEDED/ {print $2}' | sort -u | grep -vxFf "$work/own" | grep -v '^ld-linux' | sed 's/.*/Requires: &()(64bit)/')"
glibc="$(objdump -T "${objects[@]}" | grep -oE 'GLIBC_[0-9.]+' | sort -Vu | tail -1)"
cat > "$work/indium.spec" <<SPEC
Name: indium
Version: $version
Release: 1
Summary: Download files, streams and what is on web pages
License: GPL-3.0-only
URL: https://indium-app.github.io/
AutoReqProv: no
$needs
Requires: libc.so.6($glibc)(64bit)
Requires: glib-networking
Requires: (gstreamer1-plugins-good or gstreamer-plugins-good)
Recommends: (gstreamer1-plugin-libav or gstreamer-plugins-libav)
Recommends: (gstreamer1-plugin-openh264 or gstreamer-plugin-openh264)
Recommends: (gnome-keyring or kwalletmanager or kwalletmanager5 or keepassxc)
%description
Downloads files, streams, torrents and what is on web pages, with plug-ins.
%install
mkdir -p %{buildroot}; cp -a $work/files/. %{buildroot}/
%files
/usr/bin/indium
/usr/lib/indium
/usr/share/applications/org.hujk.indium.desktop
/usr/share/icons/hicolor/*/apps/org.hujk.indium.png
/usr/share/metainfo/org.hujk.indium.metainfo.xml
/usr/share/mime/packages/org.hujk.indium.xml
SPEC
# (Its programs stay as they are: nothing is stripped again, and nothing is written into them.)
rpmbuild -bb --quiet --target "$(uname -m)" --buildroot "$work/build" --define "_topdir $work/rpm" --define "_rpmdir $work" --define "_build_id_links none" --define "_buildhost indium" --define "__os_install_post %{nil}" \
    --define "_binary_payload w19T0.zstdio" --define "debug_package %{nil}" "$work/indium.spec" > "$work/log" 2>&1 || { tail -20 "$work/log"; exit 1; }
mv -f "$work/$(uname -m)"/indium-*.rpm "${deb%.deb}.rpm"
ls -la "${deb%.deb}.rpm" | awk '{print $5, $9}'; echo "needs: $(sed 's/Requires: //; s/()(64bit)//' <<< "$needs" | tr '\n' ' ') $glibc"
