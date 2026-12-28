#!/usr/bin/env bash
# On the Linux build machine: whether the .deb of package.sh can be installed, and whether its archive says so when WebKitGTK is not there.
#   installs.sh          here, for real, over a view of this machine whose changes are thrown away; and in the other systems below, as far
#                        as apt can tell from their lists of packages (which it fetches, once, to $INDIUM_HOME/build/installs)
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
export deb="$(ls "$INDIUM_HOME"/package/Indium-*.deb)" work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

for_real() {
    mount -t tmpfs none "$work" && mkdir "$work"/{up,work,all} && mount -t overlay overlay -o "lowerdir=/,upperdir=$work/up,workdir=$work/work" "$work/all" || exit 1
    # (No /sys: this machine's AppArmor is not to be told of it. No /run: nor its services.)
    mount -t proc proc "$work/all/proc"; mount --rbind /dev "$work/all/dev"; mount -t tmpfs none "$work/all/tmp"; mount -t tmpfs none "$work/all/run"
    cp "$deb" "$work/all/tmp/indium.deb"
    inside() { env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LANG=C.UTF-8 XDG_DATA_DIRS=/usr/share DEBIAN_FRONTEND=noninteractive chroot "$work/all" "$@"; }
    inside apt-get install -y /tmp/indium.deb > "$work/said" 2>&1 || { tail -20 "$work/said"; exit 1; }
    [[ "$(inside dpkg --verify indium)" == "" ]] || exit 1
    ! inside ldd /usr/lib/indium/Indium | grep 'not found' || exit 1
    inside desktop-file-validate /usr/share/applications/org.hujk.indium.desktop || exit 1
    for type in x-scheme-handler/{indium,magnet,ed2k} application/x-bittorrent; do inside gio mime "$type" | grep -q org.hujk.indium.desktop || { echo "not opened with it: $type"; exit 1; }; done
    inside apt-get purge -y indium > "$work/said" 2>&1 || { tail -20 "$work/said"; exit 1; }
    ! ls -d "$work"/all/{usr/lib/indium,usr/bin/indium,etc/apparmor.d/org.hujk.indium} 2> /dev/null || { echo "left behind"; exit 1; }
    # The archive says what is missing, where WebKitGTK is.
    tar -xf "$INDIUM_HOME"/package/Indium-*.tar.xz -C "$work/all/tmp" && rm "$work"/all/usr/lib/*/libwebkit2gtk-4.1.so.0 || exit 1
    said="$(inside /tmp/indium/bin/indium 2>&1)" && exit 1
    [[ "$said" == *"sudo apt install libwebkit2gtk-4.1-0 "* ]] || { echo "without WebKitGTK it says: $said"; exit 1; }
}
export -f for_real

lists() { # NAME, SUITE, WHERE FROM, PARTS, ITS NEWER PACKAGES
    local place="$INDIUM_HOME/build/installs/$2" code=0
    mkdir -p "$place"/{state/lists/partial,cache/archives/partial,etc/apt.conf.d,etc/preferences.d}; : > "$place/status"
    printf "deb [trusted=yes arch=$arch] %s\n" "$3 $2 $4" ${5:+"$5 $4"} > "$place/sources"
    local apt=(apt-get -o "Dir::State=$place/state" -o "Dir::State::status=$place/status" -o "Dir::Cache=$place/cache" -o "Dir::Etc=$place/etc" -o "Dir::Etc::sourcelist=$place/sources" -o Dir::Etc::sourceparts=/dev/null
        -o "APT::Architecture=$arch" -o "APT::Architectures=$arch" -o Acquire::Languages=none -o APT::Sandbox::User=root)
    [[ -n "$(find "$place/state/lists" -name '*Packages*')" ]] || "${apt[@]}" update > "$place/said" 2>&1
    "${apt[@]}" -s install "$deb" > "$place/said" 2>&1 || code=$?
    if [[ $code == 0 ]]; then echo "ok      $1, with WebKitGTK $(sed -nE 's/^Inst libwebkit2gtk-4.1-0 \(([^ ]*).*/\1/p' "$place/said")"; else echo "FAILED  $1"; grep -E 'Depends|^E:' "$place/said"; fi
}
debian=http://deb.debian.org/debian ubuntu=http://archive.ubuntu.com/ubuntu arch="$(dpkg --print-architecture)"
[[ $arch == amd64 ]] || ubuntu=http://ports.ubuntu.com/ubuntu-ports
{
    { unshare -m bash -c for_real && echo "ok      here, for real"; } || echo "FAILED  here, for real" &
    lists "Debian 13" trixie $debian main "http://security.debian.org/debian-security trixie-security" &
    lists "Debian testing" forky $debian main &
    lists "Ubuntu 24.04" noble $ubuntu "main universe" "$ubuntu noble-updates" &
    lists "Ubuntu 26.04" resolute $ubuntu "main universe" "$ubuntu resolute-updates" &
    lists "Ubuntu 26.10" stonking $ubuntu "main universe" "$ubuntu stonking-updates" &
    wait
} | tee "$INDIUM_HOME/logs/installs.txt"
! grep -q FAILED "$INDIUM_HOME/logs/installs.txt"
