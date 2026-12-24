#!/usr/bin/env python3
"""mark_simulator.py <in.a> <out.a> <min version>: an iOS static library as one for the simulator. The code is the same arm64; only
the platform in each object's LC_BUILD_VERSION differs (2: iOS, 7: iOS simulator). An older LC_VERSION_MIN_IPHONEOS cannot say simulator: it becomes an empty
LC_SOURCE_VERSION, of the same size, and the linker takes the object for what it is linking."""
import struct, sys
source, target, least = sys.argv[1:]
major, minor = (int(n) for n in least.split("."))
data = bytearray(open(source, "rb").read())
assert data[:8] == b"!<arch>\n", "not a static library"
at, count = 8, 0
while at < len(data):
    size = int(data[at + 48:at + 58])
    name = data[at:at + 16].decode("latin-1").strip()
    body = at + 60 + (int(name[3:]) if name.startswith("#1/") else 0)
    if data[body:body + 4] == struct.pack("<I", 0xFEEDFACF):
        commands, = struct.unpack_from("<I", data, body + 16)
        command = body + 32
        for _ in range(commands):
            kind, length = struct.unpack_from("<II", data, command)
            if kind == 0x32 and struct.unpack_from("<I", data, command + 8)[0] == 2:
                struct.pack_into("<I", data, command + 8, 7)
                count += 1
            elif kind == 0x25:
                struct.pack_into("<IIQ", data, command, 0x2A, 16, 0)
                count += 1
            command += length
    at += 60 + size + (size & 1)
open(target, "wb").write(data)
print(f"{count} objects")
