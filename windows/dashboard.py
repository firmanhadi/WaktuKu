"""Serves the dashboard to a browser on this computer, and to nobody else."""

import hmac
import json
import logging
import secrets
import threading
from datetime import date
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from reports import clean_projects, report

MAX_BODY = 2_000_000
PAGE = Path(__file__).with_name("dashboard.html")

log = logging.getLogger("waktuku")


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        if not self.is_for_this_server():
            return
        if url.path == "/":
            # The page has no data in it. It asks for that with the key.
            self.reply(200, PAGE.read_bytes(), "text/html; charset=utf-8")
        elif self.has_key():
            self.answer(url)

    def do_PUT(self):
        if self.is_for_this_server() and self.has_key():
            self.answer(urlsplit(self.path))

    def is_for_this_server(self) -> bool:
        # A website can point its own name at this computer, but cannot change this header.
        if self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}":
            return True
        self.reply_json(403, {"error": "Forbidden"})
        return False

    def has_key(self) -> bool:
        if hmac.compare_digest(self.headers.get("X-WaktuKu-Key", "").encode(), self.server.key.encode()):
            return True
        self.reply_json(403, {"error": "Open the dashboard from the WaktuKu icon near the clock."})
        return False

    def answer(self, url):
        store = self.server.open_store()
        try:
            match self.command, url.path:
                case "GET", "/api/report":
                    query = {name: values[0] for name, values in parse_qs(url.query).items()}
                    result = report(
                        store, store.projects(), date.fromisoformat(query.get("from", "")),
                        date.fromisoformat(query.get("to", "")), query.get("search", "")[:200],
                    )
                    self.reply_json(200, {**result, "paused": self.server.is_paused()})
                case "GET", "/api/projects":
                    self.reply_json(200, store.projects())
                case "PUT", "/api/projects":
                    length = int(self.headers.get("Content-Length", ""))
                    if not 0 <= length <= MAX_BODY:
                        raise ValueError("Too large.")
                    projects = clean_projects(json.loads(self.rfile.read(length)))
                    store.save_projects(projects)
                    self.reply_json(200, projects)
                case _:
                    self.reply_json(404, {"error": "Not found"})
        except ValueError as error:
            self.reply_json(400, {"error": str(error)})
        except Exception:
            log.exception("The dashboard failed")
            self.reply_json(500, {"error": "Something went wrong. Details are in recorder.log."})
        finally:
            store.close()

    def reply_json(self, status: int, value):
        self.reply(status, json.dumps(value).encode(), "application/json")

    def reply(self, status: int, body: bytes, content_type: str):
        self.send_response(status)
        for name, value in {
            "Content-Type": content_type, "Content-Length": str(len(body)), "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer",
            "Content-Security-Policy": "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
            "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
        }.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Dashboard(ThreadingHTTPServer):
    # On Windows, reusing would let another program take over the port.
    allow_reuse_address = False
    daemon_threads = True

    def __init__(self, open_store, is_paused=lambda: False):
        super().__init__(("127.0.0.1", 0), Handler)
        self.open_store = open_store
        self.is_paused = is_paused
        self.key = secrets.token_urlsafe(32)
        # Browsers don't send the part after # to servers.
        self.url = f"http://127.0.0.1:{self.server_port}/#{self.key}"
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def handle_error(self, *_):
        # Mostly browsers that close the connection early.
        log.debug("Request failed", exc_info=True)

    def stop(self):
        self.shutdown()
        self.server_close()
