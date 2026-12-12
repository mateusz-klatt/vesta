"""Diagnostics only. record: TLS front of a local devstack, saving JSON answers. replay: the same answers without a server."""
import http.client, http.server, json, os, ssl, sys, time
mode, cert, key, port, store = sys.argv[1:6]
saved = json.load(open(store)) if os.path.exists(store) else {}
DELAY = float(os.environ.get("DELAY", "0.12")); RICH = os.environ.get("RICH") == "1"
def rich(k, e):
    """Many receipts of several kinds, with a group and a next page."""
    if not RICH or k != "POST /api/budget/receipts/list": return e
    b = json.loads(e["body"]); base = b["receipts"][0]; out = []
    kinds = ["draft", "imported", "needs_review", "imported"]
    for i in range(60):
        r = dict(base, receipt_id=f"00000000-0000-4000-8000-{i:012d}", raw_shop_name=f"SKLEP TESTOWY {i % 7}", status=kinds[i % 4],
                 chain_key=f"chain{i % 7}" if i % 2 else None, total_amount=f"{i + 10}.20", source_kind="email")
        if i % 9 == 0: r["link_group"] = {"group_id": "00000000-0000-0000-0000-000000000010", "group_version": 3, "member_count": 2}
        out.append(r)
    b["receipts"] = out
    return dict(e, body=json.dumps(b))
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def answer(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path.split("?")[0]; k = f"{self.command} {path}"
        print(time.strftime("%T"), k, flush=True)
        # Like a real hestia: everything but the feature probe and sign-in needs a credential.
        if mode == "replay" and not self.headers.get("Authorization") and path not in ("/api/auth/features", "/api/login"):
            data = b'{"error":"unauthorized"}'
            self.send_response(401); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data); return
        if path == "/api/events":
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Connection", "close"); self.end_headers()
            try:
                n = 0
                while True:
                    n += 1
                    self.wfile.write((b'data: {"type":"alarm"}\n\n' if n % 5 == 0 else b'data: {"type":"state","node":40}\n\n') if RICH else b": ping\n\n"); self.wfile.flush(); time.sleep(0.4 if RICH else 5)
            except OSError: return
        if mode == "record":
            c = http.client.HTTPConnection("127.0.0.1", 8927, timeout=20)
            c.request(self.command, self.path, body, {h: v for h, v in self.headers.items() if h.lower() not in ("host", "connection", "accept-encoding")})
            r = c.getresponse(); data = r.read(); st = r.status; heads = {h: v for h, v in r.getheaders() if h.lower() in ("content-type", "x-hestia-contract-version", "retry-after", "etag")}
            saved[k] = {"status": st, "headers": heads, "body": data.decode("utf-8", "replace")}
            json.dump(saved, open(store, "w"), indent=1)
        else:
            time.sleep(DELAY)
            e = saved.get(k) or {"status": 404, "headers": {"Content-Type": "application/json"}, "body": "{\"error\":\"not_found\"}"}
            e = rich(k, e)
            st, heads, data = e["status"], e["headers"], e["body"].encode()
        self.send_response(st)
        for h, v in heads.items(): self.send_header(h, v)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = answer
s = http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key); s.socket = ctx.wrap_socket(s.socket, server_side=True); s.serve_forever()
