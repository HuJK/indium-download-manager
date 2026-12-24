#!/usr/bin/env bash
# Usage: build-site.sh <signed-dir> <out-dir>
#
# The whole site: the signed lists (<list>.json and .sig) and the icons they name as they are, lists.json, which tells the
# directory page what lists there are, and the pages. A store that is part of a bigger site has its own
# site/build.py for those; else pages/ is copied.
set -euo pipefail

signed="$(cd "$1" && pwd)"
mkdir -p "$2"
out="$(cd "$2" && pwd)"
cd "$(dirname "$0")/.."
if [[ -n "$(ls -A "$out")" ]]; then
  echo "$out is not empty" >&2
  exit 1
fi
if [[ -f site/build.py ]]; then
  python3 -I site/build.py "$out"
else
  cp -R pages/. "$out/"
fi
scripts/site-lists.sh > "$out/lists.json"
cp "$signed"/*.json "$signed"/*.json.sig "$out/"
if [[ -d "$signed/icons" ]]; then cp -R "$signed/icons" "$out/"; fi
