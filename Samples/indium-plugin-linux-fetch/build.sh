#!/bin/bash
# Builds overlay.zip: the daemon, a static linux/arm64 executable, at /opt/linux-fetch/daemon.
# The official market builds this itself from the source (plan section 15); the zip is not kept.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-$here/overlay.zip}"
work="$(mktemp -d)"
trap 'rm -f "$work/daemon"; rmdir "$work"' EXIT
(cd "$here/daemon" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o "$work/daemon" .)
python3 -I - "$work/daemon" "$out" <<'PY'
import sys, zipfile
src, out = sys.argv[1:]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for name, mode in (("opt/", 0o40755), ("opt/linux-fetch/", 0o40755)):
        info = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
        info.create_system = 3
        info.external_attr = mode << 16
        z.writestr(info, b"")
    info = zipfile.ZipInfo("opt/linux-fetch/daemon", (2026, 1, 1, 0, 0, 0))
    info.create_system = 3
    info.external_attr = 0o100755 << 16
    info.compress_type = zipfile.ZIP_DEFLATED
    z.writestr(info, open(src, "rb").read())
PY
echo "built $out"
