"""A server to download from: serve.py [BYTES [FOLDER]]. It writes its port, then each request. What is in the folder is given as it is, 1.5 MB
a second, or 0.2 under /slow/; any other name is a file of that size, 6 MB a second, or a page if it ends in .html. All with parts (Range)."""
import hashlib, http.server, os, re, sys, time

size = int(sys.argv[1]) if len(sys.argv) > 1 else 30_000_000
folder = sys.argv[2] if len(sys.argv) > 2 else None
block = b"".join(hashlib.sha256(bytes([i])).digest() for i in range(256)) * 16  # 128 KB

PAGE = """<!doctype html><title>Test page</title>
<style>body { font: 16px sans-serif; margin: 40px; background: linear-gradient(120deg, #d7ecff, #ffe9d6); min-height: 120vh } a { display: block; margin: 12px 0 }</style>
<h1>Test page</h1><p id=log>nothing yet</p>
<a href="/film.zip">a file</a><a href="/two.html" target=_blank>a new tab</a><a download=kept.txt id=blob>a blob</a><input id=name placeholder="write here">
<script>blob.href = URL.createObjectURL(new Blob(["made here"])); document.querySelector("#name").oninput = (e) => log.textContent = "wrote: " + e.target.value</script>"""

LOGIN = """<!doctype html><title>Sign in</title><body style="font: 16px sans-serif; margin: 40px"><h2>Sign in</h2>
<input placeholder=name autofocus><p><button onclick="document.cookie = 'sid=1; path=/'; location = '/two.html'">Sign in</button>"""
CHECK = """<!doctype html><title>waiting</title><body style="font: 16px sans-serif; margin: 40px"><button onclick="document.title = 'passed'">I am human</button>"""

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.path.endswith(".html"):
            body = {"/login.html": LOGIN, "/check.html": CHECK}.get(self.path, PAGE).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        part = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        at = int(part[1]) if part else 0
        print(self.path, self.headers.get("Range"), flush=True)
        own = os.path.join(folder, os.path.basename(self.path)) if folder else ""
        film = open(own, "rb").read() if os.path.isfile(own) else None
        size = len(film) if film is not None else globals()["size"]
        end = min(int(part[2]) + 1, size) if part and part[2] else size
        self.send_response(206 if part else 200)
        for name, value in [("ETag", '"1"'), ("Accept-Ranges", "bytes"), ("Content-Length", str(end - at))]:
            self.send_header(name, value)
        if part:
            self.send_header("Content-Range", f"bytes {at}-{end - 1}/{size}")
        self.end_headers()
        while at < end:
            piece = film[at:min(at + 30_000, end)] if film is not None else block[at % len(block):][:end - at]
            try:
                self.wfile.write(piece)
            except OSError:
                return
            at += len(piece)
            time.sleep(0.15 if self.path.startswith("/slow/") else 0.02)

    def log_message(self, *words):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print("port", server.server_port, flush=True)
server.serve_forever()
