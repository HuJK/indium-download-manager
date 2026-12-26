"""The site of the app's tests: python3 -I serve.py PORT. `INDIUM_SITE` is its address by a name (http://127.0.0.1.nip.io:PORT/):
what has this computer's own address does not go through the app's proxy."""
import http.server
import os
import sys
import time

# Names that no file has, with their sizes; the slow one takes its time.
MADE = {"/file.bin": 300_000, "/slow.bin": 40 << 20}
BLOCK = bytes(range(256)) * 256


class Handler(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def __init__(self, *args, **options):
        super().__init__(*args, directory=os.path.join(os.path.dirname(os.path.abspath(__file__)), "pages"), **options)

    def log_message(self, *_):
        print(time.strftime("%H:%M:%S"), self.command, self.path, self.headers.get("Range", ""), flush=True)

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = b"from a form\n" * 2000
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Disposition", 'attachment; filename="form.bin"')
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        name = self.path.split("?")[0]
        size = MADE.get(name)
        if size is None:
            return super().do_GET()
        wanted = self.headers.get("Range") or ""
        first, _, last = wanted[6:].partition("-") if wanted.startswith("bytes=") else ("0", "", "")
        at, end = int(first), min(int(last or size), size - 1) + 1
        self.send_response(206 if wanted else 200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"v1"')
        self.send_header("Content-Length", str(end - at))
        if wanted:
            self.send_header("Content-Range", f"bytes {at}-{end - 1}/{size}")
        self.end_headers()
        try:
            while at < end:
                part = BLOCK[at % len(BLOCK):][:end - at]
                self.wfile.write(part)
                at += len(part)
                if name == "/slow.bin":
                    time.sleep(0.05)
        except (BrokenPipeError, ConnectionResetError):
            pass
        print(time.strftime("%H:%M:%S"), "END", self.path, "at", at, flush=True)


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
