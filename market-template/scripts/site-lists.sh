#!/usr/bin/env bash
# Prints lists.json for the market page: which signed lists the site has, with their titles and
# public keys (the page shows the key fingerprint so people can compare it with the app).
set -euo pipefail
cd "$(dirname "$0")/.."
"$(dirname "$0")/lists.sh" > /dev/null
jq '{homepage, lists: [.lists[] | {name, file: (.name + ".json"), id, title, description, publicKey}]}' market.json
