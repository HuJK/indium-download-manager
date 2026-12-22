#!/usr/bin/env bash
# Usage: build-plugin.sh <list> <id> <out-dir> [<previous-dir> [<userscript-report.md>]]
#
# Gets one plugin's bundle, whichever way its file lists/<list>/plugins/<id>.json says:
#   - the same release is published already (<previous-dir>/<list>.json): the published file, unchanged;
#   - "prebuilt": the author's file. Nothing in it is run;
#   - else: built from the release commit, in the container its indium-build.json names.
# The author's signature on the bundle is checked in every case.
#
# Writes <out-dir>/<id>.tar, <id>.commit (the signed release commit), <id>.listing.json (what the index
# will say about it) and <id>.info (key=value lines: reused, sha256, size). With a report file (review), a
# userscript's files without a pinned hash are listed in the report instead of failing.
#
# The plugin's build is untrusted code. It runs in a container without the job's environment, but
# still only call this from jobs that have no secrets and no write permissions.
set -euo pipefail

list="$1"
id="$2"
mkdir -p "$3"
out="$(cd "$3" && pwd)"
previous="${4:-}"
if [[ -n "$previous" ]]; then previous="$(cd "$previous" && pwd)"; fi
report=""
if [[ -n "${5:-}" ]]; then report="$(cd "$(dirname "$5")" && pwd)/$(basename "$5")"; fi
cd "$(dirname "$0")/.."
root="$(pwd)"
entry="$root/lists/$list/plugins/$id.json"
policy=(--market "$root/market.json" --list "$list")
published=()
if [[ -n "$previous" && -f "$previous/$list.json" ]]; then published=(--previous "$previous/$list.json"); fi
info="$out/$id.info"
if [[ -e "$out/$id.tar" ]]; then
  echo "$out/$id.tar is there already: use an empty output folder" >&2
  exit 1
fi

market-tool check-entry "${policy[@]}" "$entry" >&2
echo "reused=false" > "$info"
if (( ${#published[@]} > 0 )); then
  market-tool reuse "$entry" "${published[@]}" --out "$out/$id.tar" --commit-out "$out/$id.commit" > "$info"
fi

if grep -qx 'reused=true' "$info"; then
  echo "$id: this release is published already, using that file" >&2
else
  work="$(mktemp -d)"
  trap 'rm -rf "${work:?}"' EXIT
  src="$work/src"
  commit="$(jq -r '.commit' "$entry")"

  # Fetch exactly the release commit. GitHub serves any reachable SHA; other hosts may need a full fetch.
  git init -q "$src"
  git -C "$src" remote add origin "$(jq -r '.repo' "$entry")"
  git -C "$src" fetch -q --depth 1 origin "$commit" || git -C "$src" fetch -q origin
  git -C "$src" cat-file commit "$commit" > "$out/$id.commit"

  if jq -e '.prebuilt' "$entry" > /dev/null; then
    if jq -e '.closedSource' "$entry" > /dev/null && ! git -C "$src" cat-file -e "$commit:README.md" 2> /dev/null; then
      echo "a closed source plugin's repository needs a README.md that says which servers it talks to and what it sends" >&2
      exit 1
    fi
    market-tool fetch-prebuilt "$entry" "${policy[@]}" --commit "$out/$id.commit" --out "$out/$id.tar" >> "$info"
  else
    git -C "$src" -c advice.detachedHead=false checkout -q "$commit"
    echo "::group::build $id" >&2
    # MARKET_BUILD_DIR: a folder Docker can mount, where the temporary one is not (Docker on a Mac).
    market-tool build "$src/$(jq -r '.path // "."' "$entry")" --entry "$entry" --work "${MARKET_BUILD_DIR:-$work}" \
      ${report:+--report "$report"} --out "$out/$id.tar" >> "$info"
    echo "::endgroup::" >&2
  fi
fi
market-tool describe "$entry" "${policy[@]}" ${published[@]+"${published[@]}"} \
  --commit "$out/$id.commit" --bundle "$out/$id.tar" > "$out/$id.listing.json"
