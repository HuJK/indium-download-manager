"""The app's own files, as Desktop/App/build.gradle.kts makes them (AppFiles): files.py REPOSITORY OUT"""
import json, pathlib, re, shutil, sys

root, out = map(pathlib.Path, sys.argv[1:3])
shutil.rmtree(out, ignore_errors=True)
for source, name in [("App/BuiltinPlugins", "BuiltinPlugins"), ("App/PreinstalledPlugins", "PreinstalledPlugins"), ("App/Licenses", "Licenses"), ("Desktop/App/licenses", "Licenses")]:
    shutil.copytree(root / source, out / name, dirs_exist_ok=True)
for windows in ["mingw", "rust-windows", "vcruntime", "webview2"]:
    (out / f"Licenses/{windows}.txt").unlink()

tables = {"en": {}}
for key, entry in json.loads((root / "Translations/App/Localizable.xcstrings").read_text())["strings"].items():
    for language, value in entry.get("localizations", {}).items():
        # Off Apple's systems there are no plural forms (LocalText.fill): the general one is used.
        unit = value.get("stringUnit") or value.get("variations", {}).get("plural", {}).get("other", {}).get("stringUnit")
        if unit:
            tables.setdefault(language, {})[key] = unit["value"]
quote = lambda text: '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'
version = re.search(r'MARKETING_VERSION: "(.*?)"', (root / "project.yml").read_text())[1]
about = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDisplayName</key><string>Indium</string>
<key>CFBundleShortVersionString</key><string>{version}</string>
</dict></plist>
"""
for language, table in tables.items():
    folder = out / "Languages" / language
    folder.mkdir(parents=True)
    (folder / "Localizable.strings").write_text("".join(f"{quote(k)} = {quote(v)};\n" for k, v in table.items()))
    (folder / "Info.plist").write_text(about)
