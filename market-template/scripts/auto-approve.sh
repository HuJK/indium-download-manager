#!/usr/bin/env bash
# Usage: auto-approve.sh <pr-number> <head-sha> <review-dir>
#
# Merges an update that needs nobody, for lists with "autoApprove" in market.json: the same author, the
# same way in, a newer version, no new permissions (`market-tool check-update`). Prints why when it does not.
#
# Runs with write access, from the default branch's checkout. It runs nothing from the pull request or the
# plugin: the one file the PR may change is read as data, and the bundle from the review (which could have
# been tampered with) counts only because it is the file the author signed.
# Needs GH_TOKEN (contents, pull requests and actions: write) and GH_REPO.
set -euo pipefail

pr="$1"
sha="$2"
review="$(cd "$3" && pwd)"
cd "$(dirname "$0")/.."
stop() { echo "not merged by itself: $*"; exit 0; }

data="$(gh api "repos/$GH_REPO/pulls/$pr")"
[[ "$(jq -r '.head.sha' <<< "$data")" == "$sha" ]] || stop "the PR moved on"
[[ "$(jq -r '.state' <<< "$data")" == open && "$(jq -r '.draft' <<< "$data")" == false ]] || stop "it is not open"
[[ "$(jq -r '.base.ref' <<< "$data")" == "$(jq -r '.base.repo.default_branch' <<< "$data")" ]] || stop "it is not for the main branch"
# One changed file: then the checks that ran on the PR were this repository's own.
files="$(gh api "repos/$GH_REPO/pulls/$pr/files?per_page=2")"
[[ "$(jq 'length' <<< "$files")" == 1 && "$(jq -r '.[0].status' <<< "$files")" == modified ]] || stop "it is more than one changed file"
file="$(jq -r '.[0].filename' <<< "$files")"
[[ "$file" =~ ^lists/([a-z0-9]{1,32})/plugins/([a-z0-9][a-z0-9._-]{0,63})\.json$ ]] || stop "it is not a plugin"
list="${BASH_REMATCH[1]}"
id="${BASH_REMATCH[2]}"
[[ "$(jq -r --arg n "$list" '.lists[] | select(.name == $n) | .autoApprove // false' market.json)" == true ]] \
  || stop "people look at every version of $list"

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
mkdir -p "$work/new" "$work/previous"
gh api -H "Accept: application/vnd.github.raw+json" "repos/$(jq -r '.head.repo.full_name' <<< "$data")/contents/$file?ref=$sha" > "$work/new/$id.json"
scripts/fetch-previous.sh "$list" "$work/previous"
commit="$(jq -r '.commit' "$work/new/$id.json")"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || stop "bad commit"
[[ "$(jq -r '.repo' "$work/new/$id.json")" == "$(jq -r '.repo' "$file")" ]] || stop "another repository"
git init -q "$work/src"
git -C "$work/src" fetch -q --depth 1 "$(jq -r '.repo' "$file")" "$commit"
git -C "$work/src" cat-file commit "$commit" > "$work/commit"

if reasons="$(market-tool check-update "$file" "$work/new/$id.json" --commit "$work/commit" --bundle "$review/bundles/$list-$id.tar" \
  --previous "$work/previous/$list.json" --market market.json --list "$list")"; then
  gh pr merge "$pr" --squash --match-head-commit "$sha"
  # A merge by a workflow's own token starts no other workflow.
  gh workflow run publish.yml
  echo "merged"
else
  stop "$reasons"
fi
