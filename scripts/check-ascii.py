#!/usr/bin/env python3
"""Checks that the code is plain ASCII: printable characters, tabs and line ends (docs/architecture-next.md, languages).

    python3 -I scripts/check-ascii.py [FOLDER]

Looks at every file git knows or would add (this repository, or the one in FOLDER), and at the file names. Any other
character is written as an escape: \\u{2026} in Swift, \\u2026 in JavaScript, JSON and Python, &hellip; in HTML.

Left out:
  Translations/, locales/   what people read in their own language belongs there
  *.md, docs/, content/     documents for people
  App/Licenses/, licenses/  the licences of others, word for word
  CQuickJS/                 QuickJS-ng as its authors published it, with their names in it
  files that are not text   recognised by a zero byte
"""
import os, re, subprocess, sys

ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LEFT_OUT = re.compile(r"(^|/)(Translations|locales)/|\.md$|^docs/|^site/content/|^App/Licenses/|^(Desktop/App|Android/app|LinuxApp)/licenses/|/CQuickJS/")
BAD = re.compile(rb"[^\t\n\r\x20-\x7e]")


def main():
    listed = subprocess.run(["git", "-C", ROOT, "ls-files", "-coz", "--exclude-standard"], capture_output=True, check=True).stdout
    problems = files = 0
    for name in sorted(filter(None, listed.split(b"\0"))):
        path = os.path.join(os.fsencode(ROOT), name)
        if BAD.search(name):
            problems += 1
            print(f"{ascii(os.fsdecode(name))}: the file's name")
        if LEFT_OUT.search(os.fsdecode(name)) or not os.path.isfile(path) or os.path.islink(path): continue
        data = open(path, "rb").read()
        if b"\0" in data: continue
        files += 1
        for number, line in enumerate(data.split(b"\n"), 1):
            found = BAD.search(line)
            if found:
                problems += 1
                print(f"{os.fsdecode(name)}:{number}:{found.start() + 1}: {ascii(line.decode(errors='replace').strip())[:140]}")
    print(f"{problems} problems ({files} files)")
    return 1 if problems else 0


sys.exit(main())
