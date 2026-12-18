"""A stand-in hestia for the smoke test: fixed synthetic answers over TLS on 127.0.0.1.

Usage: server.py CERT KEY PORT
Tokens are made up at start, so they never expire in the repository and open nothing.
"""
import base64
import http.server
import json
import pathlib
import ssl
import sys
import time
from datetime import datetime, timedelta, timezone

USER = "example"
PUBLIC = {("GET", "/api/auth/features"), ("POST", "/api/login")}


def session_token(now: float) -> str:
    payload = {"username": USER, "expiry": int(now) + 30 * 86400, "generation": 1, "purpose": "native", "jti": "A" * 22}
    encoded = base64.urlsafe_b64encode(json.dumps(payload).encode()).decode().rstrip("=")
    return f"v2.{encoded}.{'A' * 43}"


def load_answers() -> dict:
    answers = json.loads(pathlib.Path(__file__).with_name("answers.json").read_text())
    expiry = datetime.now(timezone.utc) + timedelta(days=30)
    answers["POST /api/login"] = {"ok": True, "user": USER, "token": session_token(time.time())}
    answers["POST /api/auth/device-token"] = {
        "token": f"hdt1.{'A' * 43}",
        "token_id": "00000000-0000-4000-8000-000000000001",
        "scope": "device",
        "actor": USER,
        "owner": USER,
        "owner_key": "A" * 43,
        "issued_permissions": [f"budget.{name}" for name in (
            "receipts.add", "receipts.edit", "receipts.match", "receipts.view", "view")],
        "expires_at": expiry.isoformat(timespec="seconds"),
    }
    # Tomorrow, so that midnight during a run does not push it out of the list.
    start, end = ((datetime.now() + timedelta(days=days)).date().isoformat() for days in (1, 2))
    answers["GET /api/calendars/instances"] = {
        "enabled": True, "truncated": False, "groups": [{"id": "example"}],
        "instances": [{
            "instance_id": "example-event", "event_id": "example-event", "revision": 1, "group": "example",
            "summary": "Example event", "location": "", "start": {"date": start}, "end": {"date": end},
            "all_day": True, "status": "confirmed", "recurrence_id": None,
        }],
    }
    return answers


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    answers: dict = {}

    def log_message(self, *args):
        pass

    def reply(self, status: int, body: dict):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def events(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            while True:
                self.wfile.write(b": ping\n\n")
                self.wfile.flush()
                time.sleep(5)
        except OSError:
            pass

    def answer(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path.split("?")[0]
        print(self.command, path, flush=True)
        if (self.command, path) not in PUBLIC and not self.headers.get("Authorization"):
            self.reply(401, {"error": "unauthorized"})
        elif path == "/api/events":
            self.events()
        else:
            body = self.answers.get(f"{self.command} {path}")
            self.reply(404 if body is None else 200, {"error": "not_found"} if body is None else body)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = answer


def main():
    cert, key, port = sys.argv[1:4]
    Handler.answers = load_answers()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
