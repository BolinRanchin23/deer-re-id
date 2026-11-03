"""Subscribe or unsubscribe this browser from DeerID hog Web Push alerts."""
from http.server import BaseHTTPRequestHandler
import json
import os

from reveal_downloader.web_push import handle_subscription

MAX_BODY = 8192


class handler(BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        self._handle("POST")

    def do_DELETE(self) -> None:
        self._handle("DELETE")

    def _handle(self, method: str) -> None:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length < 2 or length > MAX_BODY:
            return self._send(400, {"ok": False, "error": "invalid push subscription"})
        try:
            payload = json.loads(self.rfile.read(length))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return self._send(400, {"ok": False, "error": "invalid push subscription"})
        status, response = handle_subscription(
            os.environ, method, payload, self.headers.get("User-Agent", "")
        )
        self._send(status, response)

    def _send(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
