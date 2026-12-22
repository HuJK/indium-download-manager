"""Static server for the simulator tests.
- Logs the headers a captured download carries.
- /protected/* only answers requests that carry the cookie set by downloads.html.
- /api/link, /api/token and /signed/* imitate an expiring signed link (sample-media plugin):
  /api/link hands out a link with an old token, which /signed/* refuses with 403 until the
  plugin's onError asks /api/token for the current one."""
import http.server
import json
import os
import sys
import urllib.parse

TOKEN = "fresh-token"

# Minimal BitTorrent HTTP tracker for bt-seed's --tracker (local tests only):
# info_hash -> {peer_id: (ip, port, bytes left)}.
SWARMS = {}


def bencode(value):
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, bytes):
        return b"%d:%s" % (len(value), value)
    if isinstance(value, str):
        return bencode(value.encode())
    if isinstance(value, dict):
        return b"d" + b"".join(bencode(k) + bencode(v) for k, v in sorted(value.items())) + b"e"
    raise TypeError(type(value))


class Handler(http.server.SimpleHTTPRequestHandler):
    def send_json(self, value):
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        if url.path == "/api/link":
            name = os.path.basename(query.get("file", ["b.bin"])[0])
            self.send_json({"url": "http://localhost:%d/signed/%s?token=expired" % (self.server.server_port, name)})
            return
        if url.path == "/announce":
            # Every test peer is 127.0.0.1, and libtorrent keeps one peer per IP by default, so
            # only hand out seeders other than the one asking (by peer_id).
            raw = urllib.parse.parse_qs(url.query, encoding="latin-1")
            info_hash = raw.get("info_hash", [""])[0].encode("latin-1")
            peer_id = raw.get("peer_id", [""])[0]
            port = int(raw.get("port", ["0"])[0])
            left = int(raw.get("left", ["1"])[0])
            swarm = SWARMS.setdefault(info_hash, {})
            if raw.get("event", [""])[0] == "stopped":
                swarm.pop(peer_id, None)
            elif port:
                swarm[peer_id] = (self.client_address[0], port, left)
            seeds = [(ip, p) for pid, (ip, p, l) in swarm.items() if l == 0 and pid != peer_id and ip.count(".") == 3]
            compact = b"".join(bytes(map(int, ip.split("."))) + p.to_bytes(2, "big") for ip, p in seeds)
            sys.stderr.write("[tracker] %s port=%d left=%d -> %d seed(s)\n" % (info_hash.hex(), port, left, len(seeds)))
            body = bencode({"interval": 30, "peers": compact})
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if url.path == "/api/token":
            self.send_json({"token": TOKEN})
            return
        if url.path.startswith("/signed/"):
            token = query.get("token", [""])[0]
            sys.stderr.write("[signed] %s token=%s\n" % (url.path, token))
            if token != TOKEN:
                self.send_error(403, "signature expired")
                return
            self.path = "/files/sub/" + os.path.basename(url.path)
            super().do_GET()
            return
        if url.path.startswith("/media/"):
            sys.stderr.write("[media] %s referer=%r\n" % (url.path, self.headers.get("Referer")))
        if self.path.startswith(("/files/", "/protected/")):
            sys.stderr.write("[download] %s cookie=%r ua=%r referer=%r\n" % (
                self.path, self.headers.get("Cookie"), self.headers.get("User-Agent"),
                self.headers.get("Referer")))
        if self.path.startswith("/protected/"):
            if "session=demo" not in (self.headers.get("Cookie") or ""):
                self.send_error(403, "login required")
                return
            body = b"secret file: only reachable with the browser's session cookie\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Disposition", 'attachment; filename="secret.txt"')
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        super().do_GET()


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "www"))
    http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
