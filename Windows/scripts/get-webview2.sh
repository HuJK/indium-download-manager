#!/usr/bin/env bash
# Gets what Packages/DMWebView2 needs of Microsoft's WebView2 SDK (BSD 3-Clause; Desktop/App/licenses/webview2.txt): the header and the small
# loader. The engine itself is part of Windows. WEBVIEW2_NUPKG: the package, if it is there already; else it is downloaded (10 MB, nuget.org).
set -euo pipefail
version=1.0.4402.50 sha256=ce932a5fc2e49a050839434eec3d31f8ff0b7cb8e2ffcc79cb541b256f4b1f2b
top="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="${INDIUM_WINDOWS_SCRATCH:-/Volumes/DATA/scratch/indium-windows}"
package="${WEBVIEW2_NUPKG:-$scratch/webview2/webview2.nupkg}"; out="$top/Packages/DMWebView2/Binaries"
if [ ! -f "$package" ]; then
    mkdir -p "$(dirname "$package")"
    curl -fsSL --retry 3 -A curl -o "$package" "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/$version/microsoft.web.webview2.$version.nupkg"
fi
[ "$(shasum -a 256 "$package" | cut -d' ' -f1)" = "$sha256" ] || { echo "error: $package is not WebView2 $version" >&2; exit 1; }
mkdir -p "$out/include" "$out/windows-x64"
unzip -p "$package" build/native/include/WebView2.h > "$out/include/WebView2.h"
unzip -p "$package" build/native/x64/WebView2Loader.dll > "$out/windows-x64/WebView2Loader.dll"
ls -l "$out"/* | awk 'NF > 8 { print $5, $9 }'
