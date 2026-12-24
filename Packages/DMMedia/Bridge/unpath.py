#!/usr/bin/env python3
"""unpath.py <file> <folder> <sdk>: takes where this Mac keeps the build and the SDK out of a file a library writes how it
was configured into (and then into the app). Leaves the file alone when there is nothing to take out."""
import sys

path, folder, sdk = sys.argv[1:]
text = open(path, encoding="utf-8").read()
new = text.replace(folder, "").replace(sdk, "SDK")
if new != text:
    open(path, "w", encoding="utf-8").write(new)
