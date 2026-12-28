#!/usr/bin/env bash
# Builds what is behind /dev/video0 and /dev/video1 of the plug-ins' Linux environment for Windows on the Mac, with mingw-w64
# (cpu.sh): indium_media.dll and .lib, in Packages/DMMedia/Binaries/windows-<cpu> (../../Packages/DMMedia/build-platform.sh). It leaves its
# codecs for build-ffmpeg.sh, which comes after it. videotest.exe, beside them, tells whether a computer's graphics card does its work.
#
#   MEDIA_CACHE   a folder with the archives (default: Vendor/.cache); what is missing is downloaded
#   MESON         meson to use (default: from PATH)
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
. "$(dirname "$0")/cpu.sh"
work="$scratch/media/codecs"; out="$top/Packages/DMMedia/Binaries/$platform"
CACHE="${MEDIA_CACHE:-$top/Vendor/.cache}" WORK="$work" LDFLAGS="$threads" "$top/Packages/DMMedia/build-platform.sh" "$platform" "$work/out"
mkdir -p "$out"
cp "$work/out/indium_media.dll" "$out/"
{ echo 'LIBRARY indium_media.dll'; echo EXPORTS; $tool-objdump -p "$out/indium_media.dll" | sed -n 's/^.* \(indium_media_[a-z_]*\)$/    \1/p' | sort -u; } > "$work/indium_media.def"
import_library "$work/indium_media.def" "$out/indium_media.lib" indium_media.dll
leaks="$(strings "$out"/indium_media.* | grep -F -e "$HOME" -e "$top" -e "$shared" | sort -u | head -5 || true)"
[ -z "$leaks" ] || { printf 'error: paths of this computer are in it:\n%s\n' "$leaks" >&2; exit 1; }
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
