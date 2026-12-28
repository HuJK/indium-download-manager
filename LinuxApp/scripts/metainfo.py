"""metainfo.py ROOT VERSION DAY OUT: what software centers show of the app, in every language."""
import json, pathlib, sys
import xml.etree.ElementTree as xml

root, version, day, out = pathlib.Path(sys.argv[1]), *sys.argv[2:]
texts = json.loads((root / "Translations/Linux/metainfo.json").read_text(encoding="utf-8"))
app = xml.parse(root / "LinuxApp/desktop/org.hujk.indium.metainfo.xml").getroot()
at = [part.tag for part in app].index("name") + 1
description = xml.Element("description")
for parent, tag, key in [(None, "summary", "summary"), (description, "p", "description")]:
    for language, text in sorted(texts[key].items(), key=lambda one: (one[0] != "en", one[0])):
        one = xml.Element(tag, {} if language == "en" else {"xml:lang": language})
        one.text = text
        if parent is None:
            app.insert(at, one)
            at += 1
        else:
            parent.append(one)
app.insert(at, description)
release = app.find("releases/release")
release.set("version", version)
release.set("date", day)
xml.indent(app)
xml.ElementTree(app).write(out, encoding="utf-8", xml_declaration=True)
