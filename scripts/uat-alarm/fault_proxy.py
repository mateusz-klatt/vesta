#!/usr/bin/env python3
"""Loopback fault proxy for the alarm UAT, in place of devstack tls_proxy.py.

https://127.0.0.1:8443 (devstack leaf certificate; iOS) and http://127.0.0.1:8928 (Android, through a
reverse forward of device port 8927) -> http://127.0.0.1:8927. data/.uat-fault selects:
  off          pass through
  devices-404  /api/alarm/devices* answers hestia's empty 404, as a server before 0.94.0 does
  write-403    refuse mode changes and acknowledgements exactly as hestia before #467 did
  revoke-next  before the next /api/alarm request, revoke that request's own session on the server (jti
               deny-list row), so hestia itself answers 401. One-shot. Tokens are never logged.
"""
import asyncio
import base64
import json
import os
import pathlib
import sqlite3
import ssl
import sys
import time

from aiohttp import ClientSession, ClientTimeout, web

DATA = pathlib.Path(os.environ.get("DEVSTACK_HOME") or pathlib.Path.home() / "uat/vesta-dev") / "data"
FLAG = DATA / ".uat-fault"
UPSTREAM = f"http://127.0.0.1:{os.environ.get('HESTIA_WEB_PORT') or 8927}"
HOP = {"connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade", "content-length"}


def revoke(authorization):
    payload = authorization.removeprefix("Bearer ").split(".")[1]
    claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    con = sqlite3.connect(DATA / "hestia.db", timeout=10)
    with con:
        con.execute("INSERT OR IGNORE INTO auth_session_revocations (jti, username, expires_at, revoked_at) "
                    "VALUES (?,?,?,?)", (claims["jti"], claims["username"], int(claims["expiry"]), time.time()))
    con.close()


async def main():
    client = ClientSession(timeout=ClientTimeout(total=None), auto_decompress=False, trust_env=False)

    async def handle(request):
        flag = FLAG.read_text().strip() if FLAG.exists() else "off"
        if flag == "devices-404" and request.path.startswith("/api/alarm/devices"):
            return web.Response(status=404)
        if flag == "write-403" and (request.method, request.path) in {
                ("PUT", "/api/alarm/mode"), ("POST", "/api/alarm/events/ack")}:
            return web.json_response({"ok": False, "error": "browser_session_required"}, status=403)
        bearer = request.headers.get("Authorization", "")
        if flag == "revoke-next" and request.path.startswith("/api/alarm/") and bearer.startswith("Bearer v2."):
            FLAG.write_text("off")
            revoke(bearer)
        headers = [(k, v) for k, v in request.headers.items() if k.lower() not in HOP]
        async with client.request(request.method, UPSTREAM + str(request.rel_url), headers=headers,
                                  data=await request.read() or None, allow_redirects=False) as up:
            response = web.StreamResponse(status=up.status, reason=up.reason)
            for k, v in up.headers.items():
                if k.lower() not in HOP:
                    response.headers.add(k, v)
            await response.prepare(request)
            async for chunk in up.content.iter_any():
                await response.write(chunk)
            await response.write_eof()
            return response

    app = web.Application(client_max_size=64 * 1024 * 1024)
    app.router.add_route("*", "/{tail:.*}", handle)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    tls.load_cert_chain(DATA / "tls/leaf.crt", DATA / "tls/leaf.key")
    await web.TCPSite(runner, "127.0.0.1", int(os.environ.get("UAT_TLS_PORT") or 8443), ssl_context=tls).start()
    await web.TCPSite(runner, "127.0.0.1", 8928).start()
    await asyncio.Event().wait()


if not (DATA / ".vesta-devstack").is_file():
    sys.exit(f"refusing: {DATA} was not created by scripts/devstack/devstack.sh")
asyncio.run(main())
