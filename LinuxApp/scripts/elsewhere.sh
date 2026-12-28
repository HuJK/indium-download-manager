#!/usr/bin/env bash
# On the Linux build machine: the packages in other systems, in containers (podman): the .rpm is installed with the system's own tool, looked at,
# started and removed; the AppImage is started in the same system without what the .rpm had it install.
#   elsewhere.sh [fedora] [opensuse]      pictures of a web page and of a film: $INDIUM_HOME/shots/<system>-{rpm,appimage}-{page,film}.png
# The systems and what the tests need in them are fetched, once, to $INDIUM_HOME/podman. The containers use the network as it is here.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
store="$INDIUM_HOME/podman"; mkdir -p "$store"
pod() { podman --root "$store/root" --runroot "$store/run" "$@"; }
rpm="$(ls "$INDIUM_HOME"/package/Indium-*.rpm)" appimage="${rpm%.rpm}.AppImage"
[[ $# -gt 0 ]] || set -- fedora opensuse

for system in "$@"; do
    more=
    case "$system" in
        fedora) from=registry.fedoraproject.org/fedora:43 get="dnf -y -q install" lose="dnf -y -q remove"
            tools="xorg-x11-server-Xvfb xdotool ImageMagick dbus-daemon python3 openssl desktop-file-utils procps-ng sway grim gcc pkgconf-pkg-config wayland-devel libxkbcommon-devel google-noto-sans-cjk-fonts glibc-langpack-en fuse3" ;;
        opensuse) from=registry.opensuse.org/opensuse/tumbleweed:latest get="zypper -q --non-interactive --no-gpg-checks install --allow-unsigned-rpm" lose="zypper -q --non-interactive remove --clean-deps"
            more=--recommends # as on a desktop: this image has it off
            tools="xorg-x11-server-Xvfb xdotool ImageMagick dbus-1-daemon python3 openssl desktop-file-utils procps sway grim gcc pkgconf-pkg-config wayland-devel libxkbcommon-devel google-noto-sans-cjk-fonts glibc-locale fuse3" ;;
        *) echo "no such system: $system"; exit 1 ;;
    esac
    name="indium-on-$system"
    if ! pod image exists "$name"; then
        pod rm -f "$name-made" > /dev/null 2>&1 || true
        pod run --name "$name-made" --net=host "$from" sh -c "$get $tools" > "$INDIUM_HOME/logs/$name.txt" 2>&1 || { tail -5 "$INDIUM_HOME/logs/$name.txt"; exit 1; }
        pod commit -q "$name-made" "$name" > /dev/null; pod rm "$name-made" > /dev/null
    fi
    # What bubblewrap, which confines the web pages, and FUSE and sway need: on a real system they have it.
    pod run --rm --net=host --device /dev/fuse --cap-add=SYS_ADMIN,NET_ADMIN,SYS_NICE --security-opt seccomp=unconfined --security-opt apparmor=unconfined --security-opt unmask=ALL --shm-size 1g \
        -v "$INDIUM_HOME:$INDIUM_HOME" -e "INDIUM_HOME=$INDIUM_HOME" -e "system=$system" -e "get=$get $more" -e "lose=$lose" -e "rpm=$rpm" -e "appimage=$appimage" "$name" \
        bash "$INDIUM_ROOT/LinuxApp/test/elsewhere.sh" || { echo "FAILED  $system"; failed=1; }
done
exit "${failed:-0}"
