#!/usr/bin/env python3
"""licenses.py <out.txt> <known.txt>=<cargo metadata .json>...: the notices of the Rust crates that are in the Windows libraries (ed2k, WebAssembly)
and not in the lists that every edition shows (App/Licenses/njmule.txt, wasmtime.txt).
`cargo metadata --filter-platform x86_64-pc-windows-gnu --format-version 1` gives the input."""
import json, pathlib, re, sys
crates, texts = {}, {}
for word in sys.argv[2:]:
    known, meta = word.split("=", 1)
    known, meta = pathlib.Path(known).read_text(encoding="utf-8"), json.load(open(meta, encoding="utf-8"))
    packages, nodes = {p["id"]: p for p in meta["packages"]}, {n["id"]: n for n in meta["resolve"]["nodes"]}
    seen, todo = set(), [meta["resolve"]["root"]]
    while todo:
        at = todo.pop()
        if at in seen:
            continue
        seen.add(at)
        todo += [d["pkg"] for d in nodes[at]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
    for p in (packages[i] for i in seen):
        line = f"{p['name']} {p['version']} ("
        # (The two lists are written a little differently.)
        if p["source"] is None or re.search(r"(^|[\s,(])" + re.escape(f"{p['name']} {p['version']}") + r"([\s,;)]|$)", known, re.M):
            continue
        crates[line + (p["license"] or "see its source") + ")"] = p
for name, p in sorted(crates.items()):
    folder = pathlib.Path(p["manifest_path"]).parent
    for file in sorted(folder.iterdir()):
        if file.is_file() and re.match(r"(?i)(licen[cs]e|copying|notice|unlicense|copyright)", file.name):
            body = "\n".join(line.rstrip() for line in file.read_text(encoding="utf-8", errors="replace").strip().splitlines())
            texts.setdefault(re.sub(r"\s+", " ", body), (body, []))[1].append(p["name"])
parts = ["Rust libraries that only the Windows version has\n" + "\n".join(sorted(crates))]
for body, names in sorted(texts.values(), key=lambda v: (-len(v[1]), v[1][0])):
    parts.append("== " + ", ".join(names) + " ==\n" + body)
pathlib.Path(sys.argv[1]).write_text("\n\n".join(parts) + "\n", encoding="utf-8")
print(f"{len(crates)} crates, {len(texts)} texts")
