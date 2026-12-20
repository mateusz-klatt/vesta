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
import contextlib
import fcntl
import json
import os
import pathlib
import sqlite3
import ssl
import stat
import sys
import tempfile
import time

from aiohttp import ClientSession, ClientTimeout, web

DATA = pathlib.Path(os.environ.get("DEVSTACK_HOME") or pathlib.Path.home() / "uat/vesta-dev") / "data"
FLAG = DATA / ".uat-fault"
UPSTREAM = f"http://127.0.0.1:{os.environ.get('HESTIA_WEB_PORT') or 8927}"
HOP = {"connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade", "content-length"}


class RefusedError(RuntimeError):
    pass


def _lstat_no_symlinks(path: pathlib.Path, *, label: str) -> os.stat_result:
    if not path.is_absolute():
        raise RefusedError(f"refusing: {label} must be an absolute path")
    prefix = pathlib.Path("/")
    info = None
    for part in path.parts[1:]:
        prefix = prefix / part
        try:
            info = os.lstat(prefix)
        except OSError as exc:
            raise RefusedError(f"refusing: missing {label}: {path}") from exc
        if stat.S_ISLNK(info.st_mode):
            raise RefusedError(f"refusing: {label} contains a symlink: {prefix}")
    if info is None:
        raise RefusedError(f"refusing: invalid {label}: {path}")
    return info


def _require_devstack_dir() -> None:
    data_info = _lstat_no_symlinks(DATA, label="devstack data directory")
    if not stat.S_ISDIR(data_info.st_mode) or data_info.st_uid != os.getuid():
        raise RefusedError(f"refusing: {DATA} is not a directory owned by the current user")
    marker_info = _lstat_no_symlinks(DATA / ".vesta-devstack", label="devstack marker")
    if not stat.S_ISREG(marker_info.st_mode) or marker_info.st_uid != os.getuid():
        raise RefusedError(f"refusing: {DATA} was not created by scripts/devstack/devstack.sh")


@contextlib.contextmanager
def _fault_lock():
    _require_devstack_dir()
    lock_path = DATA / ".uat-fault.lock"
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(lock_path, flags, 0o600)
    except OSError as exc:
        raise RefusedError(f"refusing: cannot open fault lock {lock_path}: {exc}") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise RefusedError(f"refusing: fault lock is not an owned regular file: {lock_path}")
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def _update_flag_if(expected: str, new_value: str) -> bool:
    with _fault_lock():
        if _read_flag() != expected:
            return False
        _write_flag(new_value)
        return True


def _write_flag(value: str) -> None:
    _require_devstack_dir()
    try:
        existing = os.lstat(FLAG)
    except FileNotFoundError:
        existing = None
    if existing is not None and (stat.S_ISLNK(existing.st_mode) or not stat.S_ISREG(existing.st_mode)):
        raise RefusedError(f"refusing: fault flag is not a regular file: {FLAG}")
    fd, tmp_name = tempfile.mkstemp(prefix=f".{FLAG.name}.", suffix=".tmp", dir=str(DATA))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(value)
        os.replace(tmp_name, FLAG)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise


def _read_flag() -> str:
    try:
        info = os.lstat(FLAG)
    except FileNotFoundError:
        return "off"
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        return "off"
    return FLAG.read_text().strip()


def _parse_and_check_revoke(authorization):
    _require_devstack_dir()
    db_path = DATA / "hestia.db"
    db_info = _lstat_no_symlinks(db_path, label="devstack database")
    if not stat.S_ISREG(db_info.st_mode) or db_info.st_uid != os.getuid():
        raise RefusedError("refusing: not the local devstack database")
    payload = authorization.removeprefix("Bearer ").split(".")[1]
    claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    jti = claims["jti"]
    username = claims["username"]
    expiry = int(claims["expiry"])
    if not isinstance(jti, str) or not jti or not isinstance(username, str) or not username:
        raise ValueError("invalid bearer claims")
    return db_path, jti, username, expiry


def revoke(db_path, jti, username, expiry):
    con = sqlite3.connect(db_path, timeout=10)
    try:
        with con:
            con.execute("INSERT OR IGNORE INTO auth_session_revocations (jti, username, expires_at, revoked_at) "
                        "VALUES (?,?,?,?)", (jti, username, expiry, time.time()))
    finally:
        con.close()


async def main():
    client = ClientSession(timeout=ClientTimeout(total=None), auto_decompress=False, trust_env=False)

    async def handle(request):
        flag = _read_flag()
        if flag == "devices-404" and request.path.startswith("/api/alarm/devices"):
            return web.Response(status=404)
        if flag == "write-403" and (request.method, request.path) in {
                ("PUT", "/api/alarm/mode"), ("POST", "/api/alarm/events/ack")}:
            return web.json_response({"ok": False, "error": "browser_session_required"}, status=403)
        bearer = request.headers.get("Authorization", "")
        if (flag == "revoke-next" or flag.startswith("revoking:")) and request.path.startswith("/api/alarm/") and bearer.startswith("Bearer v2."):
            try:
                db_path, jti, username, expiry = _parse_and_check_revoke(bearer)
                claim = f"revoking:{jti}"
                if flag == "revoke-next":
                    # Atomically claim this session under the shared lock before committing to SQLite,
                    # and clear only if the flag still holds our claim so a concurrent seed proxy command wins.
                    if _update_flag_if("revoke-next", claim):
                        revoke(db_path, jti, username, expiry)
                        _update_flag_if(claim, "off")
                elif flag == claim:
                    revoke(db_path, jti, username, expiry)
                    _update_flag_if(claim, "off")
            except (RefusedError, OSError, sqlite3.Error, ValueError, KeyError, IndexError) as exc:
                print(f"fault_proxy: revoke-next refused: {exc}", file=sys.stderr, flush=True)
                return web.json_response({"ok": False, "error": "uat_proxy_refused"}, status=500)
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


if __name__ == "__main__":
    try:
        _require_devstack_dir()
    except RefusedError as exc:
        sys.exit(str(exc))
    asyncio.run(main())
