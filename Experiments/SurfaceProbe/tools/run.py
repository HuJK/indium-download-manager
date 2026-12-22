#!/usr/bin/env python3 -I
"""Runs SurfaceProbe once on the simulator and collects what it writes.

usage: python3 -I tools/run.py NAME [--video] [--timeout S] -- -scenario X -mode overlay ...

Everything after `--` goes to the app as launch arguments. While the app runs this script
watches its Documents folder for `host-<marker>` files: `mem-*` markers measure the memory of the
app and its WebKit processes, other markers take a screenshot. Results go to results/NAME/.
"""
import json, os, re, shutil, signal, subprocess, sys, time

UDID = os.environ.get("PROBE_UDID", "7053AFFC-A379-4E2E-BAEF-8DF1D01CCF74")
BUNDLE = "com.example.surfaceprobe"
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DERIVED = os.environ.get("PROBE_DERIVED_DATA", os.path.join(os.environ.get("TMPDIR", "/tmp"), "SurfaceProbe-derived"))
APP = os.path.join(DERIVED, "Build/Products/Debug-iphonesimulator/SurfaceProbe.app")


def sh(*args, check=True, capture=True):
    r = subprocess.run(args, capture_output=capture, text=True)
    if check and r.returncode != 0:
        raise SystemExit(f"failed: {' '.join(args)}\n{r.stderr}")
    return r.stdout.strip() if capture else ""


def launchd_pid():
    out = sh("ps", "-axo", "pid,command")
    for line in out.splitlines():
        if "launchd_sim" in line and UDID in line:
            return int(line.split()[0])
    return None


def descendants(root):
    out = sh("ps", "-axo", "pid,ppid,rss,command")
    rows = []
    for line in out.splitlines()[1:]:
        parts = line.split(None, 3)
        if len(parts) == 4:
            rows.append((int(parts[0]), int(parts[1]), int(parts[2]), parts[3]))
    kids, found = {root}, []
    changed = True
    while changed:
        changed = False
        for pid, ppid, rss, cmd in rows:
            if ppid in kids and pid not in kids:
                kids.add(pid); found.append((pid, rss, cmd)); changed = True
    return found


def footprint(pid):
    r = subprocess.run(["footprint", str(pid)], capture_output=True, text=True)
    m = re.search(r"phys_footprint:\s*([\d.]+)\s*([KMG]B)", r.stdout)
    if not m:
        m = re.search(r"Footprint:\s*([\d.]+)\s*([KMG]B)", r.stdout)
    if not m:
        return None
    v = float(m.group(1))
    return v / 1024 if m.group(2) == "KB" else (v * 1024 if m.group(2) == "GB" else v)


def measure_memory():
    root = launchd_pid()
    procs = []
    for pid, rss, cmd in descendants(root):
        m = re.search(r"(com\.apple\.WebKit\.\w+|SurfaceProbe)", cmd)
        name = m.group(1) if m else os.path.basename(cmd.split()[0])
        if "WebKit" in cmd or "SurfaceProbe" in cmd:
            procs.append({"pid": pid, "name": name, "rssMB": round(rss / 1024, 1), "footprintMB": footprint(pid)})
    total_rss = sum(p["rssMB"] for p in procs)
    total_fp = sum(p["footprintMB"] or 0 for p in procs)
    return {"t": time.time() * 1000, "processes": procs, "totalRssMB": round(total_rss, 1), "totalFootprintMB": round(total_fp, 1),
            "webContentCount": sum(1 for p in procs if "WebContent" in p["name"])}


def main():
    argv = sys.argv[1:]
    app_args = []
    if "--" in argv:
        i = argv.index("--")
        app_args = argv[i + 1:]
        argv = argv[:i]
    name = argv[0]
    video = "--video" in argv
    timeout = 240
    if "--timeout" in argv:
        timeout = int(argv[argv.index("--timeout") + 1])
    out_dir = os.path.join(HERE, "results", name)
    os.makedirs(out_dir, exist_ok=True)

    sh("xcrun", "simctl", "terminate", UDID, BUNDLE, check=False)
    sh("xcrun", "simctl", "install", UDID, APP)
    docs = os.path.join(sh("xcrun", "simctl", "get_app_container", UDID, BUNDLE, "data"), "Documents")
    os.makedirs(docs, exist_ok=True)
    for f in os.listdir(docs):
        if f.startswith(("report-", "host-")) or f == "live.jsonl":
            os.remove(os.path.join(docs, f))
    open(os.path.join(docs, "pending"), "w").close()

    rec = None
    video_path = os.path.join(out_dir, "video.mp4")
    video_t0 = None
    if video:
        rec = subprocess.Popen(["xcrun", "simctl", "io", UDID, "recordVideo", "--codec=h264", "--force", video_path],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        # Wait for "Recording started".
        t_end = time.time() + 10
        while time.time() < t_end:
            line = rec.stdout.readline()
            if "Recording started" in line or not line:
                video_t0 = time.time() * 1000
                break

    launched_at = time.time() * 1000
    sh("xcrun", "simctl", "launch", UDID, BUNDLE, *app_args)
    memory = []
    shots = []
    t_end = time.time() + timeout
    while time.time() < t_end and os.path.exists(os.path.join(docs, "pending")):
        for f in sorted(os.listdir(docs)):
            if not f.startswith("host-"):
                continue
            marker = f[5:]
            if marker.startswith("mem-"):
                time.sleep(1.0)
                m = measure_memory()
                m["marker"] = marker
                memory.append(m)
                print(f"memory {marker}: {m['totalFootprintMB']} MB footprint, {m['webContentCount']} WebContent")
            else:
                png = os.path.join(out_dir, marker + ".png")
                sh("xcrun", "simctl", "io", UDID, "screenshot", png)
                shots.append(png)
                print("screenshot", png)
            os.remove(os.path.join(docs, f))
        time.sleep(0.2)
    done = not os.path.exists(os.path.join(docs, "pending"))
    time.sleep(0.5)
    if rec:
        rec.send_signal(signal.SIGINT)
        try:
            rec.wait(timeout=15)
        except subprocess.TimeoutExpired:
            rec.kill()
    if "--keep" not in argv:
        sh("xcrun", "simctl", "terminate", UDID, BUNDLE, check=False)
    for f in os.listdir(docs):
        if f.startswith("report-") or f == "live.jsonl":
            shutil.copy(os.path.join(docs, f), out_dir)
    meta = {"name": name, "args": app_args, "finished": done, "launchedAt": launched_at, "videoStartedAt": video_t0,
            "memory": memory, "screenshots": [os.path.basename(s) for s in shots]}
    with open(os.path.join(out_dir, "run.json"), "w") as fh:
        json.dump(meta, fh, indent=1)
    print("finished" if done else "TIMED OUT", out_dir)


if __name__ == "__main__":
    main()
