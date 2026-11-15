#!/usr/bin/env python3
"""Local streaming proxy for adding a Codex Responses output limit."""
import argparse
import http.client
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
       "te", "trailer", "transfer-encoding", "upgrade"}


def filtered(headers):
    excluded = HOP | {s.strip().lower() for s in headers.get("Connection", "").split(",")}
    return [(k, v) for k, v in headers.items() if k.lower() not in excluded]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("upstream")
    parser.add_argument("--max-output-tokens", type=int, required=True)
    args = parser.parse_args()
    upstream = urlsplit(args.upstream)
    if upstream.scheme not in ("http", "https") or not upstream.hostname or upstream.query or upstream.fragment:
        parser.error("invalid upstream URL")

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *unused):
            pass

        def handle_request(self):
            conn = None
            try:
                if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
                    parts = []
                    while True:
                        size = int(self.rfile.readline().split(b";", 1)[0], 16)
                        if not size:
                            while self.rfile.readline().strip():
                                pass
                            break
                        parts.append(self.rfile.read(size))
                        if self.rfile.read(2) != b"\r\n":
                            raise ValueError("invalid chunk")
                    body = b"".join(parts)
                else:
                    length = int(self.headers.get("Content-Length", "0"))
                    body = self.rfile.read(length)
                content_type = self.headers.get("Content-Type", "").split(";", 1)[0].strip().lower()
                if (self.command == "POST" and urlsplit(self.path).path.endswith("/responses")
                        and content_type == "application/json" and "Content-Encoding" not in self.headers):
                    try:
                        obj = json.loads(body)
                        if isinstance(obj, dict) and "max_output_tokens" not in obj:
                            obj["max_output_tokens"] = args.max_output_tokens
                            body = json.dumps(obj).encode("utf-8")
                    except (ValueError, UnicodeDecodeError):
                        pass
                headers = {k: v for k, v in filtered(self.headers)
                           if k.lower() not in ("host", "content-length")}
                headers["Content-Length"] = str(len(body))
                cls = http.client.HTTPSConnection if upstream.scheme == "https" else http.client.HTTPConnection
                conn = cls(upstream.hostname, upstream.port, timeout=30)
                conn.connect()
                conn.sock.settimeout(None)
                conn.request(self.command, upstream.path.rstrip("/") + self.path, body, headers)
                response = conn.getresponse()
                self.send_response_only(response.status, response.reason)
                for key, value in filtered(response.headers):
                    self.send_header(key, value)
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                while True:
                    chunk = response.read1(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except (OSError, http.client.HTTPException, ValueError):
                if conn is None or not getattr(self, "_response_started", False):
                    try:
                        self.send_error(502)
                    except OSError:
                        pass
            finally:
                if conn is not None:
                    conn.close()

        def send_response_only(self, *a, **kw):
            self._response_started = True
            return super().send_response_only(*a, **kw)

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = do_HEAD = handle_request

    parent = os.getppid()
    def watch_parent():
        while os.getppid() == parent:
            time.sleep(1)
        os._exit(0)
    threading.Thread(target=watch_parent, daemon=True).start()
    class ProxyServer(ThreadingHTTPServer):
        daemon_threads = True

    server = ProxyServer(("127.0.0.1", 0), Handler)
    print(server.server_port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
