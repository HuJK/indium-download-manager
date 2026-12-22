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
# The guides are the same, with this store's own names in the examples and its own two lists.
python3 -I - "$site" <<'PY'
import sys
from pathlib import Path
site = Path(sys.argv[1])
names = [
    ("--store OWNER/REPO --list index", "--store indium-app/indium-app-website --list store"),
    ("`OWNER/REPO` 是這個 repo，`index` 是清單的名稱（`lists/` 底下的資料夾名）。", "`store` 是清單的名稱，另一份是 `full`，見[放哪一份清單](#放哪一份清單)。"),
    ("lists/index/", "lists/store/"),
]
guide = Path("market-template/CONTRIBUTING.md").read_text(encoding="utf-8")
for old, new in names:
    if old not in guide:
        sys.exit(f"CONTRIBUTING.md no longer has: {old}")
    guide = guide.replace(old, new)
before = "## 第一次準備"
assert guide.count(before) == 1
guide = guide.replace(before, (site / "official-lists.md").read_text(encoding="utf-8") + before)
(site / "CONTRIBUTING.md").write_text(guide, encoding="utf-8")
# How anyone opens a directory of their own: as it is.
(site / "STORE.md").write_text(Path("market-template/README.md").read_text(encoding="utf-8"), encoding="utf-8")
PY
