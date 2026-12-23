#!/usr/bin/env python3
"""Synthetic alarm UAT data for the LOCAL devstack database only. Run through uatctl.sh.

  users                      create the synthetic household accounts (credentials: data/credentials-alarm, 0600)
  grants none|presence|view|full   devowner's alarm grants (manage_users is kept)
  mode auto|armed|disarmed   set the alarm mode directly
  devices mixed|arm|empty    presence enrollments
  events many|empty|add      alarm events (add: one silent fired event, no live frame)
  sensors                    entry delay 0 and synthetic door sensors
  fire                       open a synthetic door through the devstack's own listener (live event)
  free-slots                 revoke devowner's paired devices (hestia allows 5)
  proxy off|devices-404|write-403|revoke-next   the fault that fault_proxy.py simulates
  location                   put the simulator at a synthetic place (only in watch, with a udid)
  reset                      full + auto + mixed + many + sensors
  summary                    counts only
  watch <dir> [udid]         run <dir>/NNN.cmd files (one command per line), answer in NNN.done
"""
from __future__ import annotations

import contextlib
import fcntl
import json
import os
import pathlib
import secrets
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import uuid

DATA = pathlib.Path(os.environ.get("DEVSTACK_HOME") or pathlib.Path.home() / "uat/vesta-dev") / "data"
DB = DATA / "hestia.db"
CREDS = DATA / "credentials-alarm"
OWNER = "devowner"
# username -> role. Operators hold presence.report but no alarm.*; the viewer holds neither.
HOUSEHOLD = {"devpartner": "operator", "devteen": "operator", "devgran": "operator", "devviewer": "viewer"}
ALARM = ("alarm.view", "alarm.control")
GRANTS = {"none": (), "presence": ("presence.report",), "view": ("alarm.view", "presence.report"),
          "full": (*ALARM, "presence.report")}
NODES = range(40, 60)
NS = uuid.UUID("00000000-0000-4000-8000-000000000abc")
DAY = 86400.0


def _lstat_no_symlinks(path: pathlib.Path, *, label: str) -> os.stat_result:
    if not path.is_absolute():
        sys.exit(f"refusing: {label} must be an absolute path")
    prefix = pathlib.Path("/")
    info = None
    for part in path.parts[1:]:
        prefix = prefix / part
        try:
            info = os.lstat(prefix)
        except OSError:
            sys.exit(f"refusing: missing {label}: {path}")
        if stat.S_ISLNK(info.st_mode):
            sys.exit(f"refusing: {label} contains a symlink: {prefix}")
    if info is None:
        sys.exit(f"refusing: invalid {label}: {path}")
    return info


def _require_devstack_dir() -> None:
    data_info = _lstat_no_symlinks(DATA, label="devstack data directory")
    if not stat.S_ISDIR(data_info.st_mode) or data_info.st_uid != os.getuid():
        sys.exit(f"refusing: {DATA} is not a directory owned by the current user")
    marker_info = _lstat_no_symlinks(DATA / ".vesta-devstack", label="devstack marker")
    if not stat.S_ISREG(marker_info.st_mode) or marker_info.st_uid != os.getuid():
        sys.exit(f"refusing: {DATA} was not created by scripts/devstack/devstack.sh")


@contextlib.contextmanager
def _fault_lock():
    _require_devstack_dir()
    lock_path = DATA / ".uat-fault.lock"
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(lock_path, flags, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            sys.exit(f"refusing: fault lock is not an owned regular file: {lock_path}")
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def _atomic_write(path: pathlib.Path, content: str, *, mode: int = 0o600) -> None:
    _require_devstack_dir()
    if path.parent != DATA:
        sys.exit(f"refusing: write target outside devstack data directory: {path}")
    try:
        existing = os.lstat(path)
    except FileNotFoundError:
        existing = None
    if existing is not None and (stat.S_ISLNK(existing.st_mode) or not stat.S_ISREG(existing.st_mode)):
        sys.exit(f"refusing: write target is not a regular file: {path}")
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(DATA))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
        os.replace(tmp_name, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise


def connect():
    _require_devstack_dir()
    env_db_raw = os.environ.get("HESTIA_DB", "")
    if not env_db_raw:
        sys.exit("refusing: not the local devstack database")
    env_info = _lstat_no_symlinks(pathlib.Path(env_db_raw), label="HESTIA_DB")
    db_info = _lstat_no_symlinks(DB, label="devstack database")
    if (not stat.S_ISREG(db_info.st_mode) or db_info.st_uid != os.getuid()
            or not stat.S_ISREG(env_info.st_mode) or env_info.st_uid != os.getuid()
            or (env_info.st_dev, env_info.st_ino) != (db_info.st_dev, db_info.st_ino)):
        sys.exit("refusing: not the local devstack database")
    con = sqlite3.connect(DB, timeout=15)
    con.execute("PRAGMA foreign_keys=ON")
    version = con.execute("SELECT version_num FROM alembic_version").fetchone()[0]
    if version < "0048":
        sys.exit(f"refusing: database is at {version}; start the devstack first so it migrates to 0048")
    return con


def users():
    _require_devstack_dir()
    saved = {}
    try:
        creds_info = os.lstat(CREDS)
    except FileNotFoundError:
        creds_info = None
    if creds_info is not None:
        if stat.S_ISLNK(creds_info.st_mode) or not stat.S_ISREG(creds_info.st_mode) or creds_info.st_uid != os.getuid():
            sys.exit(f"refusing: {CREDS} is not an owned regular file")
        saved = dict(line.split("=", 1) for line in CREDS.read_text().splitlines() if "=" in line)
    with contextlib.closing(connect()) as con:
        present = {r[0] for r in con.execute("SELECT username FROM users")}
    for name, role in HOUSEHOLD.items():
        if name in present:
            continue
        saved[name] = secrets.token_urlsafe(24)
        # The password goes through stdin (detached session, so getpass reads it), never argv.
        result = subprocess.run([sys.executable, "-B", "-m", "hestia.auth", "add", name, "--role", role],
                                input=f"{saved[name]}\n{saved[name]}\n", text=True, capture_output=True,
                                start_new_session=True, check=False)
        if result.returncode:
            sys.exit(f"hestia.auth add {name} failed (rc={result.returncode})")
    _atomic_write(CREDS, "".join(f"{k}={v}\n" for k, v in saved.items()), mode=0o600)


def grants(con, level):
    if level not in GRANTS:
        raise ValueError(f"unknown grants level {level!r}")
    con.execute("DELETE FROM permission_grants WHERE username=? AND target_owner IS NULL "
                "AND permission_id IN ('alarm.view','alarm.control','presence.report')", (OWNER,))
    con.executemany("INSERT INTO permission_grants (username, permission_id, target_owner) VALUES (?,?,NULL)",
                    [(OWNER, p) for p in GRANTS[level]])


def mode(con, value):
    if value not in ("auto", "armed", "disarmed"):
        raise ValueError(f"unknown alarm mode {value!r}")
    con.execute("UPDATE alarm_mode SET mode=?, set_by=?, set_at=? WHERE id=1", (value, OWNER, time.time()))


def _device(con, now, user, name, platform, state, reported_ago, enrolled_ago):
    ident = str(uuid.uuid5(NS, f"{user}/{name}"))
    created = now - enrolled_ago
    con.execute("DELETE FROM budget_receipt_device_tokens WHERE id=?", (ident,))
    con.execute("INSERT INTO budget_receipt_device_tokens (id, owner, actor, device_name, token_hmac, "
                "issued_permissions, created_at, expires_at, hard_expires_at, sliding_written_at) "
                "VALUES (?,?,?,?,?,?,?,?,?,?)",
                (ident, user, user, name, secrets.token_hex(32), json.dumps(["presence.report"]),
                 created, now + 90 * DAY, now + 300 * DAY, created))
    con.execute("INSERT INTO alarm_presence (device_id, username, state, reported_at) VALUES (?,?,?,?)",
                (ident, user, state, None if reported_ago is None else now - reported_ago))
    if platform:  # only accounts without alarm.view get one, so a fired event has no push recipient here
        con.execute("INSERT INTO push_tokens (username, platform, provider, token, env, device_install_id, last_seen_at)"
                    " VALUES (?,?,?,?,?,?,?)",
                    (user, platform, "apns" if platform == "ios" else "fcm", f"uat-synthetic-{ident}",
                     "sandbox" if platform == "ios" else None, ident, now))


def devices(con, scenario):
    if scenario not in ("mixed", "arm", "empty"):
        raise ValueError(f"unknown devices scenario {scenario!r}")
    now = time.time()
    con.execute("DELETE FROM alarm_presence")
    if con.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='alarm_household_members'").fetchone():
        con.execute("DELETE FROM alarm_household_members")
    con.execute("DELETE FROM push_tokens WHERE token LIKE 'uat-synthetic-%'")
    if scenario == "mixed":
        _device(con, now, "devpartner", "Example iPhone", "ios", "home", 300, 10 * DAY)
        _device(con, now, "devpartner", "Example tablet with a deliberately long device name", None, None, None, 3600)
        _device(con, now, "devteen", "Example Pixel", "android", "away", 1200, 5 * DAY)
        _device(con, now, "devgran", "Example old phone", "android", "home", 12 * DAY, 40 * DAY)
    elif scenario == "arm":  # removing Example iPhone (home) leaves every counted member away, so Auto arms
        _device(con, now, "devpartner", "Example iPhone", "ios", "home", 300, 10 * DAY)
        _device(con, now, "devpartner", "Example spare phone", "android", "away", 900, 8 * DAY)
        _device(con, now, "devteen", "Example Pixel", "android", "away", 1200, 5 * DAY)


def _event(con, ident, at, kind, state, acked):
    con.execute("INSERT INTO alarm_events (id, node, kind, occurred_at, state, acked_by, acked_at, fire_at) "
                "VALUES (?,?,?,?,?,?,?,?)",
                (ident, 40, kind, at, state, OWNER if acked else None, at + 60 if acked else None,
                 at + 30 if state == "pending" else None))


def events(con, scenario):
    if scenario not in ("many", "empty", "add"):
        raise ValueError(f"unknown events scenario {scenario!r}")
    now = time.time()
    if scenario == "add":
        return _event(con, uuid.uuid4().hex, now, "motion", "fired", False)
    con.execute("DELETE FROM alarm_events")
    if scenario == "many":  # 130 rows = three 50-row pages, inside the 90-day retention
        for i in range(130):
            state, acked = (("pending", False), ("fired", False), ("fired", True), ("cancelled", False),
                            ("fired", False))[i] if i < 5 else (("fired", True), ("cancelled", False))[i % 2]
            _event(con, f"uat-ev-{i:04d}", now - 600 - i * 3 * 3600.0, ("door", "motion")[i % 2], state, acked)


def sensors(con):
    con.execute("UPDATE alarm_settings SET entry_delay_s=0, enabled_sensors=? WHERE id=1",
                (json.dumps([{"node": n, "kind": "door"} for n in NODES]),))


def fire():
    """A door-open report from the next synthetic node, as the devstack's own 0x7e listener takes it."""
    from hestia.protocol import build_frame, tlv

    connect().close()  # refuses anything but the devstack
    try:
        os.kill(int((DATA / "hestia.pid").read_text()), 0)
    except (OSError, ValueError):
        sys.exit("refusing: the devstack is not running")
    counter = DATA / ".uat-alarm-node"
    last = int(counter.read_text()) if counter.exists() and not counter.is_symlink() else NODES[0] - 1
    node = NODES[0] + (last + 1 - NODES[0]) % len(NODES)  # 60 s debounce is per node
    _atomic_write(counter, str(node), mode=0o600)
    frames = b"".join(
        build_frame(0x1E, 0x09, tlv(0x001F, bytes([i + 1])) + tlv(0x0047, bytes([node]))
                    + tlv(0x0046, bytes.fromhex("7105000000ff06") + bytes([state, 0])))
        for i, state in enumerate((0x17, 0x17, 0x17, 0x16)))  # a new node needs three sightings
    with socket.create_connection(("127.0.0.1", int(os.environ.get("HESTIA_LISTEN_PORT") or 8925)), timeout=5) as sock:
        sock.sendall(frames)
        time.sleep(2)  # let hestia read, commit and publish before the session closes


def run(argv, udid=None):
    name, *rest = argv
    if name == "users":
        return users()
    if name == "fire":
        return fire()
    if name == "proxy":  # fault_proxy.py reads this flag: off | devices-404 | write-403 | revoke-next
        _require_devstack_dir()
        if len(rest) != 1 or rest[0] not in ("off", "devices-404", "write-403", "revoke-next"):
            raise ValueError(f"unknown proxy fault {rest!r}")
        with _fault_lock():
            return _atomic_write(DATA / ".uat-fault", rest[0], mode=0o600)
    if name == "location":
        if not udid:
            raise ValueError("no simulator udid")
        return subprocess.run(["xcrun", "simctl", "location", udid, "set", "52.0000,20.0000"], check=True)
    if name in ("grants", "mode", "devices", "events") and len(rest) != 1:
        raise ValueError(f"{name} requires exactly one argument")
    with contextlib.closing(connect()) as con, con:
        if name == "grants": grants(con, rest[0])
        elif name == "mode": mode(con, rest[0])
        elif name == "devices": devices(con, rest[0])
        elif name == "events": events(con, rest[0])
        elif name == "sensors": sensors(con)
        elif name == "free-slots":  # with 5 paired devices the app hides Review receipts
            con.execute("UPDATE budget_receipt_device_tokens SET revoked_at=? WHERE owner=? AND revoked_at IS NULL",
                        (time.time(), OWNER))
        elif name == "reset":
            grants(con, "full"); mode(con, "auto"); devices(con, "mixed"); events(con, "many"); sensors(con)
        elif name == "summary":
            for table in ("users", "alarm_presence", "alarm_events", "push_tokens"):
                print(table, con.execute(f"SELECT count(*) FROM {table}").fetchone()[0])
            print("mode", con.execute("SELECT mode FROM alarm_mode").fetchone()[0])
            for row in con.execute("SELECT username, group_concat(permission_id) FROM permission_grants "
                                   "WHERE target_owner IS NULL GROUP BY username"):
                print(*row)
        else:
            raise ValueError(f"unknown command {name}")


def _require_control_dir(folder: pathlib.Path) -> None:
    if not folder.is_absolute():
        sys.exit(f"refusing: control directory must be an absolute path: {folder}")
    if ".." in folder.parts:
        sys.exit(f"refusing: control directory must not contain '..': {folder}")
    # Ensure no existing ancestor is a symlink before creating missing leaf directories.
    prefix = pathlib.Path("/")
    for part in folder.parts[1:]:
        prefix = prefix / part
        try:
            info = os.lstat(prefix)
        except FileNotFoundError:
            break
        if stat.S_ISLNK(info.st_mode):
            sys.exit(f"refusing: control directory contains a symlink: {prefix}")
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = _lstat_no_symlinks(folder, label="control directory")
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        sys.exit(f"refusing: control directory must be a private 0700 directory you own: {folder}")


def watch(folder, udid):
    folder = pathlib.Path(folder)
    _require_control_dir(folder)
    print(f"watching {folder}", flush=True)
    refused = set()
    while True:
        entries = sorted(folder.glob("*.cmd"))
        refused &= {cmd.name for cmd in entries}
        for cmd in entries:
            try:
                cmd_info = os.lstat(cmd)
            except FileNotFoundError:
                continue
            if stat.S_ISLNK(cmd_info.st_mode) or not stat.S_ISREG(cmd_info.st_mode) or cmd_info.st_uid != os.getuid():
                if cmd.name not in refused:
                    refused.add(cmd.name)
                    print(f"refusing unsafe command entry: {cmd.name}", file=sys.stderr, flush=True)
                continue
            lines = [line for line in cmd.read_text(encoding="utf-8").splitlines() if line.strip()]
            cmd.unlink()
            try:
                for line in lines:
                    print("run:", line, flush=True)
                    run(line.split(), udid)
                answer = "ok"
            except (Exception, SystemExit) as error:  # report to the test instead of dying, keep KeyboardInterrupt
                answer = f"error: {type(error).__name__}: {error}"
            fd, tmp_name = tempfile.mkstemp(prefix=f".{cmd.stem}.", suffix=".tmp", dir=str(folder))
            try:
                os.fchmod(fd, 0o600)
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    fh.write(answer)
                os.replace(tmp_name, cmd.with_suffix(".done"))
            except BaseException:
                with contextlib.suppress(OSError):
                    os.unlink(tmp_name)
                raise
        time.sleep(0.2)


if __name__ == "__main__":
    args = sys.argv[1:] or sys.exit(__doc__)
    watch(args[1], args[2] if len(args) > 2 else None) if args[0] == "watch" else run(args)
