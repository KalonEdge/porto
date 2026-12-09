#!/usr/bin/env python3
"""A release host on this Mac, for trying the updater end to end (UPDATES.md).

    scripts/update-test-server.py <folder> [port]          default port 8765

Serves the files of one folder on 127.0.0.1 only. A Range request gets the
rest of the file (206), as GitHub's release host does, and If-Range is
honoured against the ETag. Two prefixes change how a file is sent:

    /<file>          the file, slowly enough to press Cancel or quit part-way
    /drop/<file>     the first request is cut off after 40% of the file; later ones are as above
    /norange/<file>  the whole file every time, whatever was asked for

Each request is one line on standard output: path, the Range it sent, the
status, the bytes it was sent.
"""
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FOLDER = os.path.abspath(sys.argv[1])
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8765
CHUNK, PAUSE = 64 * 1024, 0.02
seen, lock = {}, threading.Lock()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *arguments):
        pass

    def do_GET(self):
        parts = self.path.split("?")[0].strip("/").split("/")
        mode = parts.pop(0) if len(parts) == 2 and parts[0] in ("drop", "norange") else "ok"
        name = parts[0] if len(parts) == 1 else ""
        path = os.path.join(FOLDER, name)
        if not name or name.startswith(".") or not os.path.isfile(path):
            self.send_error(404)
            return
        size = os.path.getsize(path)
        etag = '"%d-%d"' % (size, int(os.path.getmtime(path)))
        with lock:
            seen[self.path] = count = seen.get(self.path, 0) + 1
        asked = self.headers.get("Range")
        start = 0
        if asked and mode != "norange" and asked.startswith("bytes=") and asked.endswith("-") \
                and self.headers.get("If-Range", etag) == etag:
            try:
                start = int(asked[6:-1])
            except ValueError:
                start = 0
            if start >= size:
                start = 0
        stop = int(size * 0.4) if mode == "drop" and count == 1 else size
        status = 206 if start else 200
        self.send_response(status)
        self.send_header("Content-Type", "application/json" if name.endswith(".json") else "application/zip")
        self.send_header("Accept-Ranges", "none" if mode == "norange" else "bytes")
        self.send_header("ETag", etag)
        self.send_header("Content-Length", str(size - start))
        if start:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, size - 1, size))
        self.end_headers()
        sent = 0
        try:
            with open(path, "rb") as file:
                file.seek(start)
                while start + sent < stop:
                    data = file.read(min(CHUNK, stop - start - sent))
                    if not data:
                        break
                    self.wfile.write(data)
                    sent += len(data)
                    if size > CHUNK:
                        time.sleep(PAUSE)
        except (BrokenPipeError, ConnectionResetError):
            pass
        print("%s range=%s status=%d sent=%d of=%d" % (self.path, asked or "none", status, sent, size), flush=True)
        if stop < size:
            self.close_connection = True
            try:
                self.connection.shutdown(2)
            except OSError:
                pass


server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
server.daemon_threads = True
print("serving %s on http://127.0.0.1:%d" % (FOLDER, server.server_address[1]), flush=True)
server.serve_forever()
