#!/usr/bin/env bash
# Prints the market's lists as a JSON array of {name, secret}, for the publish matrix.
# Each list is lists/<name>/ (plugins/*.json) and is published as <name>.json,
# signed with its own key (the secret named by "signingKeySecret").
set -euo pipefail
cd "$(dirname "$0")/.."

jq -c '[.lists[] | {name, secret: .signingKeySecret}]' market.json > /dev/null
# Names become directory, file, artifact and matrix values; refuse anything unusual early.
# Letters and digits only, so "bundle-<list>-<id>" artifact names cannot be ambiguous.
while IFS= read -r name; do
  if ! [[ "$name" =~ ^[a-z0-9]{1,32}$ ]]; then
    echo "market.json: bad list name: $name" >&2
    exit 1
  fi
  [[ -d "lists/$name" ]] || { echo "market.json: lists/$name is missing" >&2; exit 1; }
done < <(jq -r '.lists[].name' market.json)
while IFS= read -r secret; do
  if ! [[ "$secret" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]]; then
    echo "market.json: bad signingKeySecret: $secret" >&2
    exit 1
  fi
done < <(jq -r '.lists[].signingKeySecret' market.json)
if [[ "$(jq '[.lists[].name] | length' market.json)" != "$(jq '[.lists[].name] | unique | length' market.json)" ]]; then
  echo "market.json: list names must be unique" >&2
  exit 1
fi
jq -c '[.lists[] | {name, secret: .signingKeySecret}]' market.json
