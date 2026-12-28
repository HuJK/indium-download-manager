"""The screens' libraries bring what is not Java's in them for all systems, and write it into a folder of the user's to load it:
natives.py LIBRARIES OUT x64|arm64. In OUT/lib they are without it, in OUT/native is that of this system, taken from there as it is
(the same as ../../Desktop/App/build.gradle.kts does for Windows)."""
import pathlib, sys, zipfile

libraries, out = map(pathlib.Path, sys.argv[1:3])
own = {"x64": "nucleus/native/linux-x64/", "arm64": "nucleus/native/linux-aarch64/"}[sys.argv[3]]
(out / "native").mkdir()
for path in sorted(libraries.glob("*.jar")):
    drawing = ".skiko-awt-runtime-" in path.name
    with zipfile.ZipFile(path) as jar:
        files = [one for one in jar.infolist() if not one.is_dir()]
        native = {one.filename for one in files if one.filename.startswith("nucleus/native/") or drawing and not one.filename.startswith("META-INF/")}
        for name in native:
            if name.endswith(".so") and (drawing or name.startswith(own)):
                to = out / "native" / name.rsplit("/", 1)[-1]
                assert not to.exists(), name
                to.write_bytes(jar.read(name))
        if not native:
            (out / "lib" / path.name).write_bytes(path.read_bytes())
        elif not drawing:
            with zipfile.ZipFile(out / "lib" / path.name, "w", zipfile.ZIP_DEFLATED) as made:
                for one in files:
                    if one.filename not in native:
                        made.writestr(zipfile.ZipInfo(one.filename), jar.read(one), zipfile.ZIP_DEFLATED)
assert any(one.name.startswith("libskiko") for one in (out / "native").iterdir()), "nothing to draw with"
