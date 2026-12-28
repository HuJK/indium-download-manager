"""What an AppImage has of the system it was built on has licences of its own: licenses.py APP TAKEN RUNTIME
TAKEN has a line for each file: where it is in APP, a tab, and which file of the system it was. RUNTIME: the licences of what an AppImage begins with.

Into APP/usr/share/doc go the copyright file of each package they are from and the licences that these point to; into the texts that the app
shows (system.txt), a list of them with the address of each one's source, and the same texts. A file without one ends it."""
import pathlib, re, subprocess, sys

app, runtime = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[3]).read_text()
taken = dict(line.split("\t") for line in pathlib.Path(sys.argv[2]).read_text().splitlines())
made = {"gtk/immodules", "schemas/gschemas.compiled"}
there = {str(one.relative_to(app)) for folder in ("bin", "gio", "gst", "gtk", "lib", "schemas", "webkit") for one in (app / folder).rglob("*") if one.is_file()} - made
if there - taken.keys(): sys.exit(f"nobody knows where these are from: {sorted(there - taken.keys())}")

# (A package may know its file by the name from before /lib and /usr/lib were one.)
ways = {way: path for path in taken.values() for way in (path, path.removeprefix("/usr"))}
owners = {}
for line in subprocess.run(["dpkg-query", "-S", *ways], capture_output=True, text=True).stdout.splitlines():
    package, _, way = line.rpartition(": ")
    if way in ways and not package.startswith("diversion "): owners[ways[way]] = package.split(",")[0].split(":")[0]
if set(taken.values()) - owners.keys(): sys.exit(f"of no package: {sorted(set(taken.values()) - owners.keys())}")

packages, sources, texts, common = sorted(set(owners.values())), {}, {}, set()
said = subprocess.run(["dpkg-query", "-W", "-f", "${Package}\t${Version}\t${source:Package}\t${source:Version}\n", *packages], capture_output=True, text=True, check=True).stdout
for package, version, source, of in sorted({tuple(line.split("\t")) for line in said.splitlines()}): sources.setdefault((source, of), []).append(f"{package} {version}")
for package in packages:
    file = pathlib.Path("/usr/share/doc") / package / "copyright"
    if not file.is_file(): sys.exit(f"{package} has no copyright file")
    text = file.read_text(errors="replace").strip() + "\n"
    texts.setdefault(text, []).append(package)
    common |= set(re.findall(r"/usr/share/common-licenses/([A-Za-z0-9.+-]*[A-Za-z0-9+])", text))
    to = app / "usr/share/doc" / package
    to.mkdir(parents=True); (to / "copyright").write_text(text)
(app / "usr/share/doc/appimage-runtime").mkdir(); (app / "usr/share/doc/appimage-runtime/copyright").write_text(runtime)
(app / "usr/share/common-licenses").mkdir()
for name in common: (app / "usr/share/common-licenses" / name).write_text((pathlib.Path("/usr/share/common-licenses") / name).read_text())

system = re.search(r'^PRETTY_NAME="(.*)"', pathlib.Path("/etc/os-release").read_text(), re.M)[1]
parts = [f"""These programs and libraries are in this AppImage as {system} has them. Only where each looks for the others was changed (RPATH), by LinuxApp/scripts/appimage.sh in Indium's source. For each source package: its version, the address of the source, and the packages made of it.

The copyright file of each package follows, then the licences that these point to, then those of what the AppImage begins with. All are in usr/share/doc and usr/share/common-licenses of the AppImage, too."""]
parts += [f"{source} {of}\nhttps://launchpad.net/ubuntu/+source/{source}/{of}\n" + "\n".join(f"    {one}" for one in made_of) for (source, of), made_of in sorted(sources.items())]
parts += [f"==== {', '.join(names)}\n\n{text}" for text, names in sorted(texts.items(), key=lambda one: one[1])]
parts += [f"==== /usr/share/common-licenses/{name}\n\n{(app / 'usr/share/common-licenses' / name).read_text()}" for name in sorted(common)]
(app / "indium/app/files/Licenses/system.txt").write_text("\n\n".join(one.strip("\n") for one in parts) + "\n\n" + runtime)
print(f"{len(taken)} files of the system, {len(packages)} packages, {len(sources)} sources")
