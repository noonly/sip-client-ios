#!/usr/bin/env python3
"""Store private attachments for the SIP iOS client."""

import argparse
import hmac
import os
from pathlib import Path
import re
import secrets
import ssl
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock


MAX_BYTES = 10 * 1024 * 1024
MAX_STORAGE = 512 * 1024 * 1024
EXPIRY_SECONDS = 7 * 24 * 60 * 60
FILE_ID = re.compile(r"[a-f0-9]{48}")
STORE_LOCK = Lock()


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(35)

    def log_message(self, format_string, *args):
        pass  # Keep bearer URLs and upload credentials out of access logs.

    def reply(self, status, content=b""):
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        if content:
            self.wfile.write(content)

    def do_POST(self):
        if self.path != "/upload":
            return self.reply(404)
        authorization = self.headers.get("Authorization", "").encode()
        if not hmac.compare_digest(authorization, self.server.authorization):
            return self.reply(401)
        try:
            size = int(self.headers["Content-Length"])
        except (TypeError, ValueError):
            return self.reply(411)
        if not 0 < size <= MAX_BYTES:
            return self.reply(413)

        data = self.rfile.read(size)
        if len(data) != size:
            return self.reply(400)
        key = secrets.token_hex(24)
        with STORE_LOCK:
            total = self.prune_and_count()
            if total + size > MAX_STORAGE:
                return self.reply(507)
            path = self.server.directory / key
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                with os.fdopen(fd, "wb") as output:
                    output.write(data)
            except OSError:
                path.unlink(missing_ok=True)
                return self.reply(500)
        self.reply(201, key.encode())

    def do_GET(self):
        key = self.path.removeprefix("/files/")
        if not self.path.startswith("/files/") or not FILE_ID.fullmatch(key):
            return self.reply(404)
        with STORE_LOCK:
            path = self.server.directory / key
            try:
                stat = path.stat()
                if time.time() - stat.st_mtime >= EXPIRY_SECONDS:
                    path.unlink(missing_ok=True)
                    return self.reply(404)
                stream = path.open("rb")
            except FileNotFoundError:
                return self.reply(404)
        with stream:
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(stat.st_size))
            self.end_headers()
            while chunk := stream.read(65536):
                self.wfile.write(chunk)

    def prune_and_count(self):
        now = time.time()
        total = 0
        for path in self.server.directory.iterdir():
            if not FILE_ID.fullmatch(path.name):
                continue
            stat = path.stat()
            if now - stat.st_mtime >= EXPIRY_SECONDS:
                path.unlink(missing_ok=True)
            else:
                total += stat.st_size
        return total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--cert", help="TLS certificate chain PEM")
    parser.add_argument("--key", help="TLS private key PEM")
    args = parser.parse_args()
    token = os.environ.get("SIP_ATTACHMENT_TOKEN", "")
    if len(token) < 24 or not token.isascii() or not token.isprintable() or " " in token:
        parser.error("SIP_ATTACHMENT_TOKEN must be a random printable ASCII token of at least 24 characters")
    if bool(args.cert) != bool(args.key):
        parser.error("specify both --cert and --key")
    if not args.cert and args.bind != "127.0.0.1":
        parser.error("use TLS for non-loopback listeners")
    args.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.directory.stat().st_mode & 0o077:
        parser.error("attachment directory must be private (chmod 700)")
    with ThreadingHTTPServer((args.bind, args.port), Handler) as server:
        server.directory = args.directory
        server.authorization = ("Bearer " + token).encode()
        if args.cert:
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(args.cert, args.key)
            server.socket = tls.wrap_socket(server.socket, server_side=True)
        print(f"Attachment service on {args.bind}:{server.server_port}", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
