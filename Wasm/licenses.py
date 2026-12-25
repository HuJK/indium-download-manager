#!/usr/bin/env python3
"""Collects the licences of everything in the library of ./host into ../App/Licenses/wasmtime.txt, word for word.
Needs cargo in PATH and the crates downloaded (build.sh does that)."""
import json
import pathlib
import subprocess

here = pathlib.Path(__file__).resolve().parent
manifest = here / "host" / "Cargo.toml"


def cargo(*arguments):
    return subprocess.run(["cargo", *arguments, "--manifest-path", str(manifest)], check=True, capture_output=True, text=True).stdout


used = set()
for target in ("aarch64-apple-ios", "aarch64-apple-ios-sim"):
    for line in cargo("tree", "--features", "interpreter", "--target", target, "-e", "normal", "--prefix", "none", "-f", "{p}").splitlines():
        name, version = line.split()[:2]
        used.add((name, version.lstrip("v")))

texts, bare = {}, {}
for package in json.loads(cargo("metadata", "--format-version", "1", "--features", "interpreter"))["packages"]:
    if (package["name"], package["version"]) not in used or package["name"] == "indium-wasm":
        continue
    label = f"{package['name']} {package['version']}"
    folder = pathlib.Path(package["manifest_path"]).parent
    files = sorted(f for f in folder.iterdir() if f.is_file() and f.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "NOTICE")))
    if not files:
        bare.setdefault(package["license"], []).append(label)
    for file in files:
        text = "\n".join(line.rstrip() for line in file.read_text(encoding="utf-8", errors="replace").strip().splitlines())
        texts.setdefault(text, []).append(label)

out = ["Wasmtime", "The runtime of WASM plug-ins, by the Bytecode Alliance, under the Apache License 2.0 with LLVM exceptions, and the Rust "
       "libraries it and Indium's part (Wasm/host in the source code) use. Under each licence, whose it is.", ""]
for text, labels in sorted(texts.items(), key=lambda item: (-len(item[1]), item[1])):
    out += ["== " + ", ".join(sorted(set(labels))) + " ==", text, ""]
for licence, labels in sorted(bare.items()):
    out += [f"== {', '.join(sorted(labels))} ==", f"{licence} (the package has no text of its own; they are above)", ""]
path = here.parent / "App" / "Licenses" / "wasmtime.txt"
path.write_text("\n".join(out), encoding="utf-8")
print(f"{path}: {len(used) - 1} packages, {len(texts)} texts, {path.stat().st_size} bytes")
