"""HTTPS server for TorrentKitTests, on 127.0.0.1 and ::1 (same port; "localhost" may resolve to
either, and libtorrent waits 30 s before retrying a web seed it could not reach) with a test
certificate for "localhost":
- /announce: a minimal BitTorrent tracker. Every test peer is 127.0.0.1 and libtorrent keeps one
  peer per IP, so it hands out every other peer of the swarm (by peer_id), compact form.
- /files/<name>: files from <files-dir>, with single Range requests (BEP 19 web seeds need them).

usage: python3 https_server.py <cert-and-key.pem> <files-dir>
Prints the port as the first line of stdout. Logs one line per request to stderr
("[tracker] port=<announced port> ..." or "[file] <name> <start>-<end>"). Exits when stdin closes.

The certificate (localhost.pem) is signed by test-ca.pem; both are throwaway test material.
"""
import http.server
import os
import socket
import ssl
import sys
import threading
import urllib.parse

ROOT = os.path.realpath(sys.argv[2])
SWARMS = {}
LOCK = threading.Lock()


def bencode(value):
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, bytes):
        return b"%d:%s" % (len(value), value)
    if isinstance(value, str):
        return bencode(value.encode())
    if isinstance(value, list):
        return b"l" + b"".join(map(bencode, value)) + b"e"
    if isinstance(value, dict):
        items = sorted((k.encode() if isinstance(k, str) else k, v) for k, v in value.items())
        return b"d" + b"".join(bencode(k) + bencode(v) for k, v in items) + b"e"
    raise TypeError(type(value))


def log(line):
    sys.stderr.write(line + "\n")
    sys.stderr.flush()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def send_body(self, code, body, headers=()):
        self.send_response(code)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path == "/announce":
            self.announce(url)
        elif url.path.startswith("/files/"):
            self.file(urllib.parse.unquote(url.path[len("/files/"):]))
        else:
            self.send_body(404, b"not found")

    do_HEAD = do_GET

    def announce(self, url):
        query = urllib.parse.parse_qs(url.query, encoding="latin-1")
        info_hash = query.get("info_hash", [""])[0].encode("latin-1")
        peer_id = query.get("peer_id", [""])[0]
        port = int(query.get("port", ["0"])[0])
        with LOCK:
            swarm = SWARMS.setdefault(info_hash, {})
            if query.get("event", [""])[0] == "stopped":
                swarm.pop(peer_id, None)
            elif port:
                swarm[peer_id] = port
            others = [p for pid, p in swarm.items() if pid != peer_id]
        log("[tracker] port=%d peers=%d" % (port, len(others)))
        peers = b"".join(bytes([127, 0, 0, 1]) + p.to_bytes(2, "big") for p in others)
        self.send_body(200, bencode({"interval": 60, "peers": peers}), [("Content-Type", "text/plain")])

    def file(self, name):
        path = os.path.realpath(os.path.join(ROOT, name))
        if not path.startswith(ROOT + os.sep) or not os.path.isfile(path):
            self.send_body(404, b"not found")
            return
        size = os.path.getsize(path)
        start, end, code = 0, size - 1, 200
        headers = [("Content-Type", "application/octet-stream"), ("Accept-Ranges", "bytes")]
        spec = self.headers.get("Range", "")
        if spec.startswith("bytes="):
            first, _, last = spec[len("bytes="):].split(",")[0].strip().partition("-")
            if first:
                start = int(first)
                end = min(int(last), size - 1) if last else size - 1
            else:
                start = max(size - int(last), 0)
            if start > end:
                self.send_body(416, b"", [("Content-Range", "bytes */%d" % size)])
                return
            code = 206
            headers.append(("Content-Range", "bytes %d-%d/%d" % (start, end, size)))
        with open(path, "rb") as f:
            f.seek(start)
            body = f.read(end - start + 1)
        log("[file] %s %d-%d" % (name, start, end))
        self.send_body(code, body, headers)


class Server6(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6


def serve(server, context):
    server.daemon_threads = True
    # Handshakes happen in accept(); a failed one (untrusted certificate) only drops that client.
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()


def main():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[1])
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    serve(server, context)
    try:
        serve(Server6(("::1", port), Handler), context)
    except OSError as error:
        log("[server] no IPv6 listener: %s" % error)
    print(port, flush=True)
    sys.stdin.read()  # the test closes stdin (or goes away) when it is done


if __name__ == "__main__":
    main()
