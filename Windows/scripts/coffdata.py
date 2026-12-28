#!/usr/bin/env python3
"""Puts the variables of COFF objects into a section of the given name (link-ffmpeg.sh; what `objcopy --rename-section` of GNU's does for x64,
and LLVM's does not for COFF): coffdata.py .tool1 OBJECT...

What begins as zero has no contents in an object: here it gets them, so that all of a tool's variables are in one piece."""
import struct, sys

name, objects = sys.argv[1].encode(), sys.argv[2:]
DATA, ZERO, WRITE, RUNS = 0x40, 0x80, 0x80000000, 0x20000000
for path in objects:
    with open(path, "rb") as file: data = bytearray(file.read())
    count, symbols, optional = struct.unpack_from("<H", data, 2)[0], struct.unpack_from("<I", data, 8)[0], struct.unpack_from("<H", data, 16)[0]
    texts = symbols + struct.unpack_from("<I", data, 12)[0] * 18
    for at in range(20 + optional, 20 + optional + count * 40, 40):
        title = bytes(data[at:at + 8]).rstrip(b"\0")
        if title.startswith(b"/"):
            begin = texts + int(title[1:])
            title = bytes(data[begin:data.index(0, begin)])
        size, place = struct.unpack_from("<II", data, at + 16)
        flags = struct.unpack_from("<I", data, at + 36)[0]
        if not flags & WRITE or flags & RUNS: continue
        kind = title.split(b"$")[0]
        if kind not in (b".data", b".bss"):
            # Whatever else can be written would stay as the run before left it.
            if size and kind not in (b".ctors", b".dtors", b".CRT"): sys.exit(f"{path}: variables in {title.decode()}")
            continue
        if flags & ZERO and size:
            data += bytes(-len(data) % 16)
            place = len(data)
            data += bytes(size)
        struct.pack_into("<8s", data, at, name)
        struct.pack_into("<I", data, at + 20, place if size else 0)
        struct.pack_into("<I", data, at + 36, flags & ~ZERO | DATA)
    with open(path, "wb") as file: file.write(data)
