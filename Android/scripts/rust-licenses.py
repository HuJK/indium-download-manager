#!/usr/bin/env python3
"""rust-licenses.py <cargo metadata .json> <App/Licenses file> [the next two...] <out.txt>: the licences of the Rust libraries that only Android's
libindium_wasm.so and libindiumed2k.so have in them; the others are in the app's own lists (wasmtime.txt, njmule.txt). `cargo metadata --filter-platform
aarch64-linux-android --format-version 1` gives the input, for Wasm/host with `--features interpreter`."""
import json, pathlib, re, sys

*inputs, out = sys.argv[1:]
crates, texts = [], {}
for described, listed in zip(inputs[::2], inputs[1::2]):
    meta, known = json.load(open(described, encoding="utf-8")), open(listed, encoding="utf-8").read()
    packages, nodes = {p["id"]: p for p in meta["packages"]}, {n["id"]: n for n in meta["resolve"]["nodes"]}
    seen, todo = set(), [meta["resolve"]["root"]]
    while todo:
        at = todo.pop()
        if at not in seen:
            seen.add(at)
            todo += [d["pkg"] for d in nodes[at]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
    for p in sorted((packages[i] for i in seen), key=lambda p: p["name"]):
        label = f"{p['name']} {p['version']} ({p['license']})"
        # Without a source: the app's own.
        if p["source"] is None or label in crates or re.search(rf"(?<![\w-]){re.escape(p['name'])}(?![\w-])", known):
            continue
        crates.append(label)
        for file in sorted(pathlib.Path(p["manifest_path"]).parent.iterdir()):
            if file.is_file() and re.match(r"(?i)(licen[cs]e|copying|notice|copyright)", file.name):
                body = "\n".join(line.rstrip() for line in file.read_text(encoding="utf-8", errors="replace").strip().splitlines())
                texts.setdefault(re.sub(r"\s+", " ", body), (body, []))[1].append(p["name"])
parts = ["Rust libraries of the WASM runtime and the ed2k engine that only the Android version has; the others are listed with those two.\n" + "\n".join(crates)]
parts += ["== " + ", ".join(names) + " ==\n" + body for body, names in sorted(texts.values(), key=lambda v: (-len(v[1]), v[1][0]))]
pathlib.Path(out).write_text("\n\n".join(parts) + "\n", encoding="utf-8")
print(f"{len(crates)} libraries, {len(texts)} texts")
