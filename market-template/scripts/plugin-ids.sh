#!/usr/bin/env bash
# Prints the plugins to build as a JSON array of {list, id}, for the publish matrix.
# Delisted plugins ("minimumVersion": "inf") are left out: build-index lists them without a bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

"$(dirname "$0")/lists.sh" > /dev/null
items=()
while IFS= read -r list; do
  for file in "lists/$list"/plugins/*.json; do
    [[ -e "$file" ]] || continue
    id="$(basename "$file" .json)"
    # Ids become file names and matrix values; refuse anything unusual early.
    if ! [[ "$id" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]]; then
      echo "bad plugin file name: $file" >&2
      exit 1
    fi
    if [[ "$(jq -r '.minimumVersion // empty' "$file")" == inf ]]; then
      echo "skip $list/$id (delisted)" >&2
      continue
    fi
    items+=("$(jq -cn --arg list "$list" --arg id "$id" '{list: $list, id: $id}')")
  done
done < <(jq -r '.lists[].name' market.json)

if (( ${#items[@]} == 0 )); then
  echo '[]'
else
  printf '%s\n' "${items[@]}" | jq -cs .
fi
