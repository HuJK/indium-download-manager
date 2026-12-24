#!/usr/bin/env bash
# Usage: release-bundles.sh <list> <list.json> <bundles-dir>
#
# Puts every bundle the signed list names into a GitHub release of this repository, where the list's
# "bundleURLs" point: release <list>-<id>-<version>, file <sha256>.tar. What is there stays as it is.
# Needs GH_TOKEN with contents: write, and GH_REPO.
set -euo pipefail

list="$1"
index="$2"
bundles="$3"
while IFS= read -r plugin; do
  id="$(jq -r '.id' <<< "$plugin")"
  version="$(jq -r '.version' <<< "$plugin")"
  sha="$(jq -r '.bundle.sha256' <<< "$plugin")"
  tag="$list-$id-$version"
  if assets="$(gh release view "$tag" --json assets --jq '.assets[].name' 2> /dev/null)"; then
    if grep -qx "$sha.tar" <<< "$assets"; then continue; fi
    gh release upload "$tag" "$bundles/$sha.tar"
    continue
  fi
  notes="$(jq -r '
    (if .release.origin == "build" then "Built from source"
     elif .release.closedSource then "The author'"'"'s file; source not public"
     elif .release.verified then "The author'"'"'s file; checked against the source by \(.release.verified.by)"
     else "The author'"'"'s file; not checked against the source" end)
    + "\n\n- \(.source.repo) `\(.source.commit)`\n- sha256 `\(.bundle.sha256)`"' <<< "$plugin")"
  gh release create "$tag" "$bundles/$sha.tar" --title "$(jq -r '.name' <<< "$plugin") $version" --notes "$notes" --latest=false
  echo "released $tag" >&2
done < <(jq -c '.plugins[] | select(.bundle)' "$index")
