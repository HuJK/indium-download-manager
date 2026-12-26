#!/bin/bash
# Links iDroid's proxy sources (GPL-2.0-or-later) into Sources/WebProxyKit: link.sh <iDroid's folder AndariumCore/Sources/AndariumCore>
set -euo pipefail
from="$(cd "${1:?the folder AndariumCore/Sources/AndariumCore of iDroid}" && pwd)"
kit="$(cd "$(dirname "$0")" && pwd)/Sources/WebProxyKit"
mkdir -p "$kit"
for name in WebProxyCertificate WebProxyHTTP WebProxyPolicy WebProxyServer; do
    [ -f "$from/$name.swift" ] || { echo "$from/$name.swift is not there" >&2; exit 1; }
    ln -sf "$from/$name.swift" "$kit/$name.swift"
done
