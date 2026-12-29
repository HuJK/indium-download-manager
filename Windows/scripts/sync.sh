#!/bin/sh
# Copies what the core is built and tested with to C:\indium\src on the Windows build machine, and takes away what is gone here.
# Times are kept, so that only what changed is built again.
set -eu
top=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}
. "$scratch/machines"
cd "$top"
# (What the build scripts here made is not git's.)
{ git ls-files -co --exclude-standard -- Packages Desktop App/BuiltinPlugins App/PreinstalledPlugins App/Licenses Samples Translations Windows project.yml Linux/include Wasm/include Wasm/wit docs \
    ':!Packages/*/Binaries/*.a' ':!docs/images'; find Packages/*/Binaries/windows-* Packages/DMWebView2/Binaries/include -type f ! -name '.*'; } | sort -u | while IFS= read -r file; do if [ -f "$file" ]; then printf '%s\n' "$file"; fi; done > "$scratch/files.txt"
# The libraries are large, and a program that still runs holds them: only those that are new.
libraries=$(grep '/Binaries/windows-' "$scratch/files.txt" || true)
# (One that is not here is taken away there, too: it is new when it comes back.)
mkdir -p "$scratch/sent"
ls "$scratch/sent" | while IFS= read -r stamp; do echo "$libraries" | tr / _ | grep -qxF "$stamp" || rm -f "$scratch/sent/$stamp"; done
: > "$scratch/new.txt"
for file in $libraries; do
    stamp="$scratch/sent/$(echo "$file" | tr / _)"
    if [ ! -f "$stamp" ] || ! cmp -s "$file" "$stamp"; then echo "$file" >> "$scratch/new.txt"; fi
done
{ grep -v '/Binaries/windows-' "$scratch/files.txt"; cat "$scratch/new.txt"; } > "$scratch/send.txt"
COPYFILE_DISABLE=1 tar --no-xattrs -cf "$scratch/src.tar" -T "$scratch/send.txt"
ssh -o BatchMode=yes "$WINDOWS" 'powershell -NoProfile -Command "New-Item -ItemType Directory -Force C:\indium\scripts, C:\indium\src | Out-Null"'
scp -q -o BatchMode=yes "$scratch/src.tar" "$scratch/files.txt" "$WINDOWS:C:/indium/"
"$top/Windows/scripts/on-windows.sh" unpack.ps1
while IFS= read -r file; do cp "$file" "$scratch/sent/$(echo "$file" | tr / _)"; done < "$scratch/new.txt"
