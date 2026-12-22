#!/usr/bin/env bash
# Usage: fetch-previous.sh <list> <out-dir>
#
# Downloads the list that is published now to <out-dir>/<list>.json (and .sig) and checks its
# signature. Writes nothing when the site has none yet (first publish). Without "siteURL" in
# market.json there is nothing to compare with, which is only a warning.
set -euo pipefail

list="$1"
mkdir -p "$2"
out="$(cd "$2" && pwd)"
cd "$(dirname "$0")/.."
site="$(jq -r '.siteURL // empty' market.json)"
if [[ -z "$site" ]]; then
  echo "::warning::market.json has no siteURL: removed plugins and changed versions are not caught" >&2
  exit 0
fi
code="$(curl -sS -L -o "$out/$list.download" -w '%{http_code}' "${site%/}/$list.json")"
case "$code" in
  200)
    curl -fsS -L -o "$out/$list.download.sig" "${site%/}/$list.json.sig"
    key="$(jq -r --arg n "$list" '.lists[] | select(.name == $n) | .previousPublicKey // .publicKey' market.json)"
    # An expired list is still what apps have seen last.
    market-tool verify --allow-expired --pubkey "$key" "$out/$list.download" >&2
    mv "$out/$list.download.sig" "$out/$list.json.sig"
    mv "$out/$list.download" "$out/$list.json"
    ;;
  404)
    echo "no published $list.json yet: first publish" >&2
    ;;
  *)
    echo "cannot fetch the published $list.json (HTTP $code)" >&2
    exit 1
    ;;
esac
