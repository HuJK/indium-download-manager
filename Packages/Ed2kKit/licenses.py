#!/usr/bin/env python3
"""licenses.py <cargo metadata .json> <njMule's folder> <out.txt>: the notices the app shows for Ed2k.framework: njMule's own, and those of
every crate linked into it for iOS. `cargo metadata --filter-platform aarch64-apple-ios --format-version 1` gives the input."""
import json, pathlib, re, sys
meta = json.load(open(sys.argv[1], encoding="utf-8"))
mule, out = pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
packages = {p["id"]: p for p in meta["packages"]}
nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
seen, todo = set(), [meta["resolve"]["root"]]
while todo:
    at = todo.pop()
    if at in seen:
        continue
    seen.add(at)
    # What is only used to build or test is not in the framework; macros are not either, but naming them does no harm.
    todo += [d["pkg"] for d in nodes[at]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
texts, crates = {}, []
for p in sorted((packages[i] for i in seen), key=lambda p: (p["name"], p["version"])):
    if p["name"] in ("ed2kkit", "njmule-engine"):
        continue
    crates.append(f"{p['name']} {p['version']} ({p['license'] or 'see its source'})")
    folder = pathlib.Path(p["manifest_path"]).parent
    for file in sorted(folder.iterdir()):
        if file.is_file() and re.match(r"(?i)(licen[cs]e|copying|notice|unlicense|copyright)", file.name):
            body = "\n".join(line.rstrip() for line in file.read_text(encoding="utf-8", errors="replace").strip().splitlines())
            texts.setdefault(re.sub(r"\s+", " ", body), (body, []))[1].append(p["name"])
parts = ["""njMule
Ed2k tasks use the engine of njMule (njmule-engine), under the GNU GPL version 3 or later. Upstream: https://github.com/njMule/njMule , commit d89859d25fc0433bea62067e72302a5c44b07861. Indium's changes (each file asks its own firewall before connecting to a peer), the program that calls the engine and how to build it are all in Indium's source code: Packages/Ed2kKit, Packages/NativeGate, scripts/build-ed2k.sh.""",
         "== NOTICE ==\n" + (mule / "NOTICE").read_text(encoding="utf-8").strip(), "== LICENSE ==\n" + (mule / "LICENSE").read_text(encoding="utf-8").strip(),
         "== Libraries used ==\n" + "\n".join(crates)]
for body, names in sorted(texts.values(), key=lambda v: (-len(v[1]), v[1][0])):
    parts.append("== " + ", ".join(names) + " ==\n" + body)
out.write_text("\n\n".join(parts) + "\n", encoding="utf-8")
print(f"{len(crates)} crates, {len(texts)} texts, {out.stat().st_size // 1024} KB")
