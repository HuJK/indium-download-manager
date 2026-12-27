#!/usr/bin/env bash
# Builds what is behind /dev/video0 and /dev/video1 of the plug-ins' Linux environment for Windows x64 on the Mac, with mingw-w64
# (Homebrew): indium_media.dll and .lib, in Packages/DMMedia/Binaries/windows-x64 (../../Packages/DMMedia/build-platform.sh). It leaves its
# codecs for build-ffmpeg.sh, which comes after it. videotest.exe, beside them, tells whether a computer's graphics card does its work.
#
#   MEDIA_CACHE   a folder with the archives (default: Vendor/.cache); what is missing is downloaded
#   MESON         meson to use (default: from PATH)
set -euo pipefail
top="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}"
work="$scratch/media/codecs"; out="$top/Packages/DMMedia/Binaries/windows-x64"; tool=x86_64-w64-mingw32
CACHE="${MEDIA_CACHE:-$top/Vendor/.cache}" WORK="$work" "$top/Packages/DMMedia/build-platform.sh" windows-x64 "$work/out"
mkdir -p "$out"
cp "$work/out/indium_media.dll" "$out/"
{ echo 'LIBRARY indium_media.dll'; echo EXPORTS; $tool-objdump -p "$out/indium_media.dll" | sed -n 's/^.* \(indium_media_[a-z]*\)$/    \1/p' | sort -u; } > "$work/indium_media.def"
"${DLLTOOL:-$(brew --prefix llvm)/bin/llvm-dlltool}" -m i386:x86-64 -d "$work/indium_media.def" -l "$out/indium_media.lib" -D indium_media.dll
leaks="$(strings "$out"/indium_media.* | grep -F -e "$HOME" -e "$top" -e "$scratch" | sort -u | head -5 || true)"
[ -z "$leaks" ] || { printf 'error: paths of this computer are in it:\n%s\n' "$leaks" >&2; exit 1; }
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
