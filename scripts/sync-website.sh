#!/usr/bin/env bash
# Copies what the official site shares with every other store (market-template/) into website/, the
# working copy of indium-app/indium-app-website. Run it after changing the template.
set -euo pipefail
cd "$(dirname "$0")/.."
site=website
mkdir -p "$site/.github/workflows" "$site/scripts" "$site/pages"
cp market-template/scripts/*.sh "$site/scripts/"
cp market-template/.github/workflows/*.yml "$site/.github/workflows/"
cp market-template/pages/app.js market-template/pages/cards.css "$site/pages/"
mkdir -p "$site/pages/locales"
cp market-template/pages/locales/*.json "$site/pages/locales/"
# The guides are the same, with this store's own names in the examples and its own two lists.
python3 -I - "$site" <<'PY'
import re
import sys
from pathlib import Path
site = Path(sys.argv[1])
guide = Path("market-template/CONTRIBUTING.md").read_text(encoding="utf-8")
own = (site / "official-lists.md").read_text(encoding="utf-8")
# official-lists.md: first the sentence on this store's lists, then, below a line, the section on which to choose.
sentence, own = own.split("\n---\n", 1)
for old, new in [
    ("--store OWNER/REPO --list index", "--store indium-app/indium-app-website --list store"),
    ("lists/index/", "lists/store/"),
]:
    if old not in guide:
        sys.exit(f"CONTRIBUTING.md no longer has: {old}")
    guide = guide.replace(old, new)
guide, found = re.subn(r"<!-- list names -->\n.*?\n<!-- /list names -->\n", lambda _: sentence.strip() + "\n", guide, flags=re.S)
guide, places = re.subn(r"<!-- own section -->\n\n", lambda _: own.strip() + "\n\n", guide)
if (found, places) != (1, 1):
    sys.exit("CONTRIBUTING.md needs one <!-- list names --> and one <!-- own section -->")
(site / "CONTRIBUTING.md").write_text(guide, encoding="utf-8")
# How anyone opens a directory of their own: as it is.
(site / "STORE.md").write_text(Path("market-template/README.md").read_text(encoding="utf-8"), encoding="utf-8")
PY
