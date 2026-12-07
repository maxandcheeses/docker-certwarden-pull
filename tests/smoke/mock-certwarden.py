#!/usr/bin/env python3
"""Mock Cert Warden for the smoke tests: just the two download endpoints certwarden-pull calls.

  GET {CW_PATH}/api/v1/download/certificates/<name>   X-API-Key: <the certificate's key>  -> fullchain PEM
  GET {CW_PATH}/api/v1/download/privatekeys/<name>    X-API-Key: <the private key's key>  -> key PEM

Data lives in $MOCK_DATA (default /smoke/mock):
  certificates/<name>.pem  certificates/<name>.apikey
  privatekeys/<name>.pem   privatekeys/<name>.apikey
Files are read on every request, so a test can swap what is served between runs.
Every request is appended to requests.log as "<type> <name> <status>" (API keys are never logged), and
"ready" is written once the server listens. Keep this file the same in all certwarden-pull repos.
"""
import hmac
import http.server
import os
import re
import ssl

DATA = os.environ.get("MOCK_DATA", "/smoke/mock")
BASE = os.environ.get("CW_PATH", "/certwarden").rstrip("/")
PORT = int(os.environ.get("CW_PORT", "4055"))
CERT = os.environ.get("MOCK_TLS_CERT", "/smoke/pki/cw.crt")
KEY = os.environ.get("MOCK_TLS_KEY", "/smoke/pki/cw.key")
ROUTE = re.compile(re.escape(BASE) + r"/api/v1/download/(certificates|privatekeys)/([A-Za-z0-9._-]+)")


def read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return None


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, code, body, ctype="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        m = ROUTE.fullmatch(self.path)
        if not m:
            self.record("-", self.path, 404)
            return self.reply(404, b'{"status":404,"message":"not found"}')
        kind, name = m.groups()
        pem = read(os.path.join(DATA, kind, name + ".pem"))
        want = read(os.path.join(DATA, kind, name + ".apikey"))
        if pem is None or want is None:
            code, body = 404, b'{"status":404,"message":"not found"}'
        elif not hmac.compare_digest(self.headers.get("X-API-Key", "").encode(), want.strip()):
            code, body = 401, b'{"status":401,"message":"unauthorized"}'
        else:
            code, body = 200, pem
        self.record(kind, name, code)
        self.reply(code, body, "application/x-pem-file" if code == 200 else "application/json")

    def record(self, kind, name, code):
        with open(os.path.join(DATA, "requests.log"), "a") as f:
            f.write(f"{kind} {name} {code}\n")

    def log_message(self, fmt, *args):
        pass


ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
ctx.load_cert_chain(CERT, KEY)
server = http.server.ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
server.socket = ctx.wrap_socket(server.socket, server_side=True)
open(os.path.join(DATA, "ready"), "w").close()
server.serve_forever()
