"""appstream.py APP: puts into the folder of a Flatpak (its files/) what a source of Flatpaks says of the app to software centers:
share/app-info, from its metainfo file, its .desktop file and its icons."""
import copy, gzip, pathlib, sys
import xml.etree.ElementTree as xml

files = pathlib.Path(sys.argv[1]) / "files"
name, lang = "org.hujk.indium", "{http://www.w3.org/XML/1998/namespace}lang"
app = xml.parse(files / f"share/metainfo/{name}.metainfo.xml").getroot()
desktop = dict(line.split("=", 1) for line in (files / f"share/applications/{name}.desktop").read_text().splitlines() if "=" in line)

# There, each language has a description of its own.
whole = app.find("description")
at = list(app).index(whole)
app.remove(whole)
for i, language in enumerate(sorted({p.get(lang) or "" for p in whole})):
    one = xml.Element("description", {lang: language} if language else {})
    for part in whole:
        if (part.get(lang) or "") == language:
            part = copy.deepcopy(part)
            part.attrib.pop(lang, None)
            one.append(part)
    app.insert(at + i, one)
for tag, item, key in [("categories", "category", "Categories"), ("keywords", "keyword", "Keywords"), ("mimetypes", "mimetype", "MimeType")]:
    group = xml.SubElement(app, tag)
    for word in filter(None, desktop[key].split(";")):
        xml.SubElement(group, item).text = word
info = files / "share/app-info"
for size in (64, 128):
    folder = info / f"icons/flatpak/{size}x{size}"
    folder.mkdir(parents=True)
    (folder / f"{name}.png").write_bytes((files / f"share/icons/hicolor/{size}x{size}/apps/{name}.png").read_bytes())
    xml.SubElement(app, "icon", type="cached", width=str(size), height=str(size)).text = f"{name}.png"
all_apps = xml.Element("components", version="0.8", origin="flatpak")
all_apps.append(app)
(info / "xmls").mkdir()
with gzip.GzipFile(info / f"xmls/{name}.xml.gz", "wb", mtime=0) as out:
    out.write(xml.tostring(all_apps, encoding="utf-8", xml_declaration=True))
