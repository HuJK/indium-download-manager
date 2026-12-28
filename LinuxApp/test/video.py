"""Has the sample plug-in of the Linux environment use the video devices as it starts: video.py PLUGIN PROGRAM (DMMediaTests' `video`)"""
import json, pathlib, sys, zipfile

plugin, program = map(pathlib.Path, sys.argv[1:])
begin = b"""#!/bin/sh
cd /tmp
(for codec in VP80 VP90; do
    /opt/linux-fetch/video encode $codec 320 240 24 $codec > said 2>&1; echo "video: encoded $codec: $? $(wc -l < said)"
    /opt/linux-fetch/video decode $codec $codec > said 2>&1; echo "video: decoded $codec: $? $(wc -l < said)"
done) &
exec /opt/linux-fetch/daemon "$@"
"""
with zipfile.ZipFile(plugin / "overlay.zip", "a", zipfile.ZIP_DEFLATED) as overlay:
    for name, content in [("begin", begin), ("video", program.read_bytes())]:
        entry = zipfile.ZipInfo(f"opt/linux-fetch/{name}", (2026, 1, 1, 0, 0, 0))
        entry.create_system, entry.external_attr, entry.compress_type = 3, 0o100755 << 16, zipfile.ZIP_DEFLATED
        overlay.writestr(entry, content)
manifest = json.loads((plugin / "plugin.json").read_text())
manifest["runtime"] |= {"init": "/opt/linux-fetch/begin", "devices": ["video"]}
(plugin / "plugin.json").write_text(json.dumps(manifest))
