"""What the programs that the app starts have of the app's: children.py OWN SEEN. It looks five times a second until the app is gone, and writes to SEEN
the programs it saw ("saw NAME"), and each connection and file of the app's that one of them had ("NAME has WHAT"). OWN is the app's INDIUM_HOME: by that
in their environment the programs are known which nobody is the parent of any more."""
import os, re, sys, time

home, seen, lines = b"INDIUM_HOME=" + sys.argv[1].encode(), sys.argv[2], set()

def read(path):
    try: return open(path, "rb").read()
    except OSError: return b""

def files(process):
    out = {}
    try: names = os.listdir(f"/proc/{process}/fd")
    except OSError: return out
    for name in names:
        try: out[name] = os.readlink(f"/proc/{process}/fd/{name}")
        except OSError: pass
    return out

def parents():
    out = {}
    for process in filter(str.isdigit, os.listdir("/proc")):
        stat = read(f"/proc/{process}/stat").rpartition(b")")[2].split()
        if stat: out[process] = stat[1].decode()
    return out

def network(process):
    """The sockets of the network that anybody has there, not those inside of this computer."""
    rows = (line.split() for kind in ("tcp", "tcp6", "udp", "udp6") for line in read(f"/proc/{process}/net/{kind}").decode().splitlines()[1:])
    return {f"socket:[{row[9]}]" for row in rows}

def is_known(process): return home in read(f"/proc/{process}/environ").split(b"\0")

def note(line):
    if line in lines: return
    lines.add(line)
    with open(seen, "a") as out: out.write(line + "\n")

app = None
for _ in range(600):
    app = next((p for p in parents() if is_known(p) and read(f"/proc/{p}/comm") == b"Indium\n"), None)
    if app: break
    time.sleep(0.1)
ours = set()
while app and os.path.exists(f"/proc/{app}"):
    # (What it says goes where they say theirs.)
    above, mine = parents(), {what for name, what in files(app).items() if int(name) > 2}
    ours |= {what for what in mine if what.startswith("/") and not re.match("/(dev/|proc/|sys/|memfd:|dmabuf:)", what)} | (network(app) & mine)
    for process in above:
        up = above.get(process)
        while up and up not in (app, "0", "1"): up = above.get(up)
        if process == app or (up != app and not is_known(process)): continue
        name = called = read(f"/proc/{process}/comm").decode().strip()
        if b"--try-video" in read(f"/proc/{process}/cmdline"): name = "try-video"
        # (Between its beginning and its own program it is still the app.)
        elif name == "Indium" or not name: continue
        had = files(process)
        if files(app) == {} or read(f"/proc/{process}/comm").decode().strip() != called: continue
        note(f"saw {name}")
        for number, what in had.items():
            if int(number) > 2 and what in ours: note(f"{name} has {'what Java runs' if re.search(r'[.]jar$|/lib/modules$', what) else re.sub(r'[0-9]+', 'N', what)}")
    time.sleep(0.2)
