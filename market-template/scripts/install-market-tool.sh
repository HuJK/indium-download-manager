#!/usr/bin/env bash
# Builds market-tool from the app repository at the commit pinned in market.json ("tool")
# and puts it on PATH (via $GITHUB_PATH on Actions, or prints the binary path).
#
# The tool is always compiled from pinned source, never downloaded as a binary or passed
# between jobs as an artifact, so the job that holds the signing key runs only reviewed code.
# Works on macOS and on Linux with Swift 6 (GitHub's ubuntu-24.04 image has it).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(jq -r '.tool.repo' "$root/market.json")"
commit="$(jq -r '.tool.commit' "$root/market.json")"
if ! [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  echo "market.json: tool.commit must be a full 40-hex commit SHA" >&2
  exit 1
fi

dest="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/market-tool-src"
rm -rf "$dest"
git init -q "$dest"
git -C "$dest" remote add origin "$repo"
git -C "$dest" fetch -q --depth 1 origin "$commit"
git -C "$dest" -c advice.detachedHead=false checkout -q FETCH_HEAD

swift build -c release --package-path "$dest/Packages/DMKit" --product market-tool >&2
bin_dir="$(swift build -c release --package-path "$dest/Packages/DMKit" --show-bin-path)"

if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "$bin_dir" >> "$GITHUB_PATH"
fi
echo "$bin_dir/market-tool"
