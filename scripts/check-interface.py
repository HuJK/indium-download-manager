#!/usr/bin/env python3
"""Checks that the screens know engines by the interface only (docs/architecture.md, the task and its engine).

    python3 -I scripts/check-interface.py

An engine that is built in and one a plug-in brings are shown and worked by the same code: what an engine has of its own it declares
(`taskOptions`, `taskInfo`) and reports. So no screen names an engine, asks whether one is built in, or talks to one directly.
"""
import os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCREENS = ["App/UI", "App/iOS", "App/Mac", "Widgets", "Packages/DMApp/Sources/DMApp/Rows", "Packages/DMApp/Sources/DMApp/Window",
           "Desktop/Core/Sources/Indium", "Desktop/App/src/main/kotlin", "Android/Core/Sources/IndiumAndroid", "Android/app/src/main/kotlin"]
NAMED = re.compile(r"EngineRef\.(http|webObject|hls|webMSE|libcurl|gopeed|libtorrent|ed2k)\b|[!=]= *\.(http|webObject|hls|webMSE|libcurl|gopeed|libtorrent|ed2k)\b"
                   r"|\"builtin/|\btorrentEngine\b|\bed2kEngine\b|\bmodel\.recordings\b|\bas\? \w*Engine\b")


def main():
    problems = files = 0
    for folder in SCREENS:
        for place, _, names in os.walk(os.path.join(ROOT, folder)):
            for name in sorted(names):
                if not name.endswith((".swift", ".kt")):
                    continue
                files += 1
                path = os.path.join(place, name)
                for number, line in enumerate(open(path, encoding="utf-8"), 1):
                    if NAMED.search(line.split("//")[0]):
                        problems += 1
                        print(f"{os.path.relpath(path, ROOT)}:{number}: {line.strip()[:160]}")
    print(f"{problems} problems ({files} files)")
    return problems != 0


if __name__ == "__main__":
    sys.exit(main())
