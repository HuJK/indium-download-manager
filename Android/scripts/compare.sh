#!/usr/bin/env bash
# Says which files of two packages are not the same. Signatures are left out.
# Usage: compare.sh ONE.apk OTHER.apk
set -euo pipefail
[[ $# == 2 ]] || { sed -n '2,3p' "$0" >&2; exit 2; }
sums() { python3 -I - "$1" <<'PYTHON'
import hashlib, re, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as package:
    for name in sorted(package.namelist()):
        if not re.fullmatch(r"META-INF/(MANIFEST\.MF|[^/]+\.(SF|RSA|DSA|EC))", name): print(hashlib.sha256(package.read(name)).hexdigest(), name)
PYTHON
}
one="$(sums "$1")" other="$(sums "$2")"
[[ "$one" != "$other" ]] || { echo "the same: $(($(wc -l <<< "$one"))) files"; exit; }
diff <(echo "$one") <(echo "$other") | sed -n 's/^[<>] [0-9a-f]* //p' | sort -u
exit 1
