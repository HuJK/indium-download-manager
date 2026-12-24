#!/usr/bin/env python3
"""Builds the IPFS demo's test data: a UnixFS directory (dag-pb, raw leaves, CIDv1, sha2-256)
with a small file and a chunked one, and the CAR files a trustless gateway would answer
(`?format=car&dag-scope=block` and `dag-scope=all`) for every node.

    python3 -I make-fixtures.py <output dir>

Writes <out>/car/<cid>.block.car, <out>/car/<cid>.all.car and <out>/fixtures.json (the CIDs,
names and file contents' sha256). Deterministic: the same output every run.
"""
import base64
import hashlib
import json
import os
import sys

RAW, DAG_PB = 0x55, 0x70
CHUNK = 256 * 1024


def varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def cid(codec, data):
    return varint(1) + varint(codec) + bytes([0x12, 0x20]) + hashlib.sha256(data).digest()


def cid_str(c):
    return "b" + base64.b32encode(c).decode().lower().rstrip("=")


def field(num, wire, payload):
    tag = varint((num << 3) | wire)
    if wire == 0:
        return tag + varint(payload)
    return tag + varint(len(payload)) + payload


def unixfs(kind, data=None, filesize=None, blocksizes=()):
    out = field(1, 0, kind)
    if data is not None:
        out += field(2, 2, data)
    if filesize is not None:
        out += field(3, 0, filesize)
    for size in blocksizes:
        out += field(4, 0, size)
    return out


def pbnode(links, data):
    # dag-pb: links first, then data (the canonical order).
    out = b""
    for hash_, name, tsize in links:
        link = field(1, 2, hash_)
        if name is not None:
            link += field(2, 2, name.encode())
        link += field(3, 0, tsize)
        out += field(2, 2, link)
    return out + field(1, 2, data)


blocks = {}  # cid bytes -> (data, child cids)


def put(codec, data, children=()):
    c = cid(codec, data)
    blocks[c] = (data, list(children))
    return c


def tsize(c):
    data, children = blocks[c]
    return len(data) + sum(tsize(x) for x in children)


def add_file(content):
    if len(content) <= CHUNK:
        return put(RAW, content)
    leaves = [put(RAW, content[i:i + CHUNK]) for i in range(0, len(content), CHUNK)]
    sizes = [len(content[i:i + CHUNK]) for i in range(0, len(content), CHUNK)]
    node = pbnode([(leaf, "", tsize(leaf)) for leaf in leaves], unixfs(2, filesize=len(content), blocksizes=sizes))
    return put(DAG_PB, node, leaves)


def add_dir(entries):
    entries = sorted(entries, key=lambda e: e[0].encode())
    node = pbnode([(c, name, tsize(c)) for name, c in entries], unixfs(1))
    return put(DAG_PB, node, [c for _, c in entries])


def car(root, scope):
    header = (bytes([0xA2, 0x65]) + b"roots" + bytes([0x81, 0xD8, 0x2A, 0x58, len(root) + 1, 0x00]) + root
              + bytes([0x67]) + b"version" + bytes([0x01]))
    out = varint(len(header)) + header
    order, stack = [], [root]
    while stack:
        c = stack.pop()
        order.append(c)
        if scope == "all":
            stack.extend(reversed(blocks[c][1]))
    for c in order:
        data = blocks[c][0]
        out += varint(len(c) + len(data)) + c + data
    return out


def pseudo(n, seed):
    out = bytearray()
    counter = 0
    while len(out) < n:
        out += hashlib.sha256(f"{seed}:{counter}".encode()).digest()
        counter += 1
    return bytes(out[:n])


def main():
    out = sys.argv[1]
    os.makedirs(os.path.join(out, "car"), exist_ok=True)
    hello = "\u4F60\u597D\uFF0CIPFS\uFF01\n".encode()
    photo = pseudo(700 * 1024, "photo")
    hello_cid = add_file(hello)
    photo_cid = add_file(photo)
    sub = add_dir([("photo.raw", photo_cid)])
    root = add_dir([("hello.txt", hello_cid), ("\u76F8\u7247", sub)])
    for c in blocks:
        for scope in ("block", "all"):
            with open(os.path.join(out, "car", f"{cid_str(c)}.{scope}.car"), "wb") as f:
                f.write(car(c, scope))
    info = {
        "root": cid_str(root),
        "hello": {"cid": cid_str(hello_cid), "sha256": hashlib.sha256(hello).hexdigest(), "size": len(hello)},
        "photo": {"cid": cid_str(photo_cid), "sha256": hashlib.sha256(photo).hexdigest(), "size": len(photo)},
        "subdir": cid_str(sub),
    }
    with open(os.path.join(out, "fixtures.json"), "w") as f:
        json.dump(info, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print(json.dumps(info, ensure_ascii=False))


main()
