#!/usr/bin/env python3
"""Takes the import stubs out of a static library (build-ed2k.sh): splitlib.py LIBRARY OBJECTS.a STUBS.a

Rust's libraries for gnullvm have them in Microsoft's short form, which is no object, and LLVM's objcopy refuses a library with one."""
import struct, sys

with open(sys.argv[1], "rb") as file: data = file.read()
assert data.startswith(b"!<arch>\n")
objects, stubs, at = [], [], 8
while at + 60 <= len(data):
    name, size = data[at:at + 16].rstrip(), int(data[at + 48:at + 58])
    body = data[at + 60:at + 60 + size]
    at += 60 + size + (size & 1)
    if name in (b"/", b"//", b"/SYM64/"): continue
    first, second = struct.unpack_from("<HH", body) if len(body) > 20 else (0, 0)
    if (first, second) == (0, 0xFFFF): stubs.append(body)
    elif first == 0xAA64: objects.append(body)
for path, members in ((sys.argv[2], objects), (sys.argv[3], stubs)):
    with open(path, "wb") as file:
        file.write(b"!<arch>\n")
        for number, body in enumerate(members):
            file.write(b"%-16s%-12d%-6d%-6d%-8o%-10d`\n" % (b"%d.o/" % number, 0, 0, 0, 0o644, len(body)) + body + b"\n" * (len(body) & 1))
print(f"{len(objects)} objects, {len(stubs)} stubs")
