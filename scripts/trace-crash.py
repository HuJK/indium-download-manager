#!/usr/bin/env python3
"""Names the functions in an entry of the app's log that says how the app ended ("The app ended with ...").

    scripts/trace-crash.py LOG [WHERE ...]

LOG is the shared text ("-": from standard input). WHERE are folders or files to look for the programs in, by their build
ids: an archive, a dSYM, a build folder. Vendor/symbols, where the build scripts keep the libraries with their names, is
always looked at.
"""
import os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FRAME = re.compile(r"^(\s*\d+) (.+) \+0x([0-9a-f]+)$")
BUILD = re.compile(r"^\s*(.+) ([0-9a-f]{32})$")


def programs(places, names):
    """Paths of programs with one of the names, by build id."""
    found = {}
    for place in places:
        for folder, _, files in os.walk(place) if os.path.isdir(place) else [(os.path.dirname(place), [], [os.path.basename(place)])]:
            for file in files:
                if file not in names:
                    continue
                path = os.path.join(folder, file)
                out = subprocess.run(["xcrun", "dwarfdump", "--uuid", path], capture_output=True, text=True).stdout
                for build in re.findall(r"UUID: ([0-9A-F-]+)", out):
                    build = build.replace("-", "").lower()
                    # A dSYM knows more than the program it was made from.
                    if build not in found or ".dSYM" in path or "/symbols/" in path:
                        found[build] = path
    return found


def name(path, offset):
    out = subprocess.run(["xcrun", "atos", "-o", path, "-arch", "arm64", "-offset", hex(offset)], capture_output=True, text=True).stdout.strip()
    return re.sub(r" \(in [^)]*\)", "", out)


def main():
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help"):
        sys.exit(__doc__)
    lines = (sys.stdin if sys.argv[1] == "-" else open(sys.argv[1], encoding="utf-8")).read().splitlines()
    ids = {m[1].strip(): m[2] for m in map(BUILD.match, lines) if m}
    paths = programs([os.path.join(ROOT, "Vendor", "symbols"), *sys.argv[2:]], set(ids))
    for line in lines:
        m = FRAME.match(line)
        path = m and paths.get(ids.get(m[2], ""))
        # The address after a call: the call is before it.
        print(f"{line}  {name(path, max(int(m[3], 16) - (0 if m[1].strip() == '0' else 1), 0))}" if path else line)


main()
