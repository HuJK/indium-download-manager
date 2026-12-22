#!/usr/bin/env bash
# Usage: build-index.sh <list> <bundles-dir> <out-dir> <serial>
#
# Builds <out-dir>/<list>.json from lists/<list>/ and what build-plugin.sh left in <bundles-dir>. Every plugin
# in the published list must still be there (plugins leave by "minimumVersion": "inf", so apps keep
# learning they were pulled), no published version may change, and the serial must grow.
set -euo pipefail

list="$1"
bundles="$2"
site="$3"
serial="$4"
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$site"
entry="$(jq -c --arg n "$list" '.lists[] | select(.name == $n)' "$root/market.json")"
args=(
  --registry "$root/lists/$list"
  --bundles "$bundles"
  --market-id "$(jq -r '.id' <<< "$entry")"
  --market-name "$(jq -r '.title' <<< "$entry")"
  --serial "$serial"
  --expires-days "$(jq -r '.expiresDays // 30' <<< "$entry")"
  --index-name "$list.json"
  --market "$root/market.json"
  --list "$list"
  --out "$site"
)
homepage="$(jq -r '.homepage // empty' "$root/market.json")"
if [[ -n "$homepage" ]]; then args+=(--homepage "$homepage"); fi
while IFS= read -r url; do args+=(--bundle-url "${url//\{list\}/$list}"); done < <(jq -r '.bundleURLs[]' "$root/market.json")
previous="$(mktemp -d)"
trap 'rm -rf "${previous:?}"' EXIT
"$root/scripts/fetch-previous.sh" "$list" "$previous"
if [[ -f "$previous/$list.json" ]]; then
  args+=(--previous "$previous/$list.json" --previous-pubkey "$(jq -r '.previousPublicKey // .publicKey' <<< "$entry")")
fi
market-tool build-index "${args[@]}"
