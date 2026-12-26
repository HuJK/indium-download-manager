#!/usr/bin/env python3
"""Makes app/src/main/kotlin/org/hujk/indium/ui/Symbols.kt: the pictures that stand for the iPhone's symbols. Apple's own may
only be used in apps for its devices; these are Lucide's (ISC). Run on any computer: symbols.py <folder with Lucide's icons/*.svg>"""
import re, sys, xml.etree.ElementTree as ET
from pathlib import Path

VERSION = "1.96.0"
# The name the shared code uses, and Lucide's. A "+" fills the outline.
NAMES = """
arrow.clockwise=rotate-cw arrow.down.circle=circle-arrow-down arrow.down.circle.fill=circle-arrow-down arrow.up=arrow-up
arrow.up.arrow.down=arrow-up-down arrow.up.circle=circle-arrow-up checkmark=check checkmark.circle=circle-check
checkmark.circle.fill=circle-check chevron.backward=chevron-left chevron.down=chevron-down chevron.forward=chevron-right
chevron.up.down=chevrons-up-down clock=clock curlybraces=braces doc.fill=+file doc.on.doc=copy doc.text=file-text
document.badge.plus=file-plus-corner ellipsis=ellipsis ellipsis.circle=circle-ellipsis exclamationmark.bubble=message-square-warning
exclamationmark.circle=circle-alert exclamationmark.circle.fill=circle-alert exclamationmark.triangle=triangle-alert
exclamationmark.triangle.fill=triangle-alert externaldrive=hard-drive flame=flame folder=folder folder.badge.gearshape=folder-cog
folder.badge.minus=folder-minus folder.badge.plus=folder-plus folder.badge.questionmark=folder-search folder.fill=+folder gearshape=settings
globe=globe info.circle=info link=link list.bullet.below.rectangle=layout-list lock.fill=lock lock=lock
lock.open.trianglebadge.exclamationmark=lock-open magnifyingglass=search minus.circle=circle-minus moon.zzz.fill=+moon music.note=music
pause=+pause pause.circle.fill=circle-pause pencil=pencil person.crop.circle=circle-user person.crop.circle.badge.exclamationmark=user-lock pip.enter=picture-in-picture-2
pip.exit=picture-in-picture play=+play play.circle.fill=circle-play play.rectangle=square-play plus=plus
plus.square.on.square=copy-plus puzzlepiece.extension=puzzle questionmark.bubble=message-circle-question-mark
questionmark.bubble.fill=message-circle-question-mark questionmark.circle=circle-question-mark safari=compass shippingbox=package
sidebar.leading=panel-left sidebar.trailing=panel-right slider.horizontal.3=sliders-horizontal square.and.arrow.down=download
square.and.arrow.up=share square.on.square=copy stop=+square stop.circle=circle-stop sun.max.fill=sun trash=trash-2
tray.full=inbox wifi.exclamationmark=wifi-off xmark=x xmark.circle.fill=circle-x xmark.shield=shield-x film=film clipboard=clipboard-paste
gobackward.10=rotate-ccw goforward.10=rotate-cw captions.bubble=captions waveform=audio-lines eye=eye eye.slash=eye-off star=star terminal=square-terminal checklist=list-checks
"""


def number(x):
    return f"{float(x):.3f}".rstrip("0").rstrip(".")


def path(tag, a):
    n = lambda key: float(a.get(key, 0))
    if tag == "path":
        # Each begins at a place of its own, also when it follows another here.
        # What follows the first place stays relative to it.
        first = re.match(r"m\s*(-?[\d.]+)[\s,]*(-?[\d.]+)\s*(?=(.?))", a["d"])
        if not first:
            return a["d"]
        rest = a["d"][first.end():]
        return f"M{first[1]} {first[2]}" + ("l" if re.match(r"[-\d.]", rest) else "") + rest
    if tag == "circle" or tag == "ellipse":
        rx, ry = (n("r"), n("r")) if tag == "circle" else (n("rx"), n("ry"))
        rx_, ry_ = number(rx), number(ry)
        return f"M{number(n('cx') - rx)} {a['cy']}a{rx_} {ry_} 0 1 0 {number(2 * rx)} 0a{rx_} {ry_} 0 1 0 {number(-2 * rx)} 0z"
    if tag == "line":
        return f"M{a['x1']} {a['y1']}L{a['x2']} {a['y2']}"
    if tag in ("polyline", "polygon"):
        points = re.findall(r"-?[\d.]+", a["points"])
        return "M" + "L".join(f"{x} {y}" for x, y in zip(points[::2], points[1::2])) + ("z" if tag == "polygon" else "")
    if tag == "rect":
        x, y, w, h, r = n("x"), n("y"), n("width"), n("height"), n("rx") or n("ry")
        c = lambda dx, dy: f"a{number(r)} {number(r)} 0 0 1 {number(dx)} {number(dy)}" if r else ""
        return f"M{number(x + r)} {number(y)}h{number(w - 2 * r)}{c(r, r)}v{number(h - 2 * r)}{c(-r, r)}h{number(2 * r - w)}{c(-r, -r)}v{number(2 * r - h)}{c(r, -r)}z"
    raise SystemExit(f"unknown: {tag}")


folder = Path(sys.argv[1])
if "--names" in sys.argv:
    print("\n".join(sorted({pair.split("=")[1].lstrip("+") for pair in NAMES.split()})))
    raise SystemExit
# Two that need no picture of anybody's.
rows = ['    "circle" to "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0z",', '    "line.3.horizontal" to "M4 7h16M4 12h16M4 17h16",']
for pair in sorted(NAMES.split()):
    name, picture = pair.split("=")
    root = ET.parse(folder / (picture.lstrip("+") + ".svg")).getroot()
    data = "".join(path(e.tag.split("}")[1], e.attrib) for e in root)
    rows.append(f'    "{name}" to "{"+" if picture[0] == "+" else ""}{data}",')
out = Path(__file__).resolve().parent.parent / "app/src/main/kotlin/org/hujk/indium/ui/Symbols.kt"
out.write_text(f'''package org.hujk.indium.ui

// Made by scripts/symbols.py from Lucide {VERSION} (ISC License, https://lucide.dev/license).

/** Outlines on a grid of 24, by the names the shared code has for them. "+": filled. */
internal val symbols = mapOf(
''' + "\n".join(rows) + "\n)\n")
print(len(rows), "symbols")
