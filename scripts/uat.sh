#!/bin/bash
# Opt-in UAT flow (VestaUATTests, scheme VestaUAT, UAT build configuration) against the LOCAL
# dev hestia (~/uat/vesta-dev devstack). See docs/UAT.md.
#
#   UAT_DEVICE_UDID       simulator UDID (required; a concrete UDID, never a name). It must be
#                         Shutdown: the run erases it before and after, so use a dedicated one.
#   UAT_CREDENTIALS_FILE  HESTIA_USER=… / HESTIA_PASSWORD=… of the devstack's synthetic fixture
#                         account (required): a regular file you own, mode 0600. The run snapshots
#                         it once into its private temp dir; only that path is passed on.
#   UAT_OUT_DIR           host directory for NN-<screen>-ios.png + skipped-ios.txt (required; no
#                         symlink anywhere in the path, no iOS output in it yet). Files are
#                         published there only after the credential scan passes.
#   UAT_CA_CERT           the devstack CA (~/uat/vesta-dev/data/tls/ca.crt, required). The probe,
#                         the test and the app trust TLS only through it.
#   UAT_BASE_URL          default https://127.0.0.1:8443: https to a literal loopback IP only
#                         (127.0.0.0/8 or ::1); never `localhost`, never plain http.
#   UAT_DEVSTACK_DB       optional path to the devstack SQLite DB (default
#                         $HOME/uat/vesta-dev/data/hestia.db): regular file you own, no symlinks;
#                         opened read-only after the run to confirm session logout.
#   UAT_RESULT_BUNDLE     optional NEW path (must not exist) to keep the .xcresult after a clean scan
#   UAT_APPEARANCE        light (default) or dark: the simulator's appearance for the whole run
#   UAT_ALARM_PLAN        optional: main | refusals | expiry | all. When set, runs VestaAlarmUATTests
#                         instead of the default parity walk (VestaUATFlowTests). Requires
#                         UAT_ALARM_CONTROL_DIR and `scripts/uat-alarm/uatctl.sh seed watch`.
#   UAT_ALARM_CONTROL_DIR private 0700 host directory (no symlinks) shared with `alarm_uat.py watch`;
#                         required iff UAT_ALARM_PLAN is set.
#   UAT_SCAN_CONTEXT      1: print the masked surroundings of a credential-scan hit (debugging)
#
# Fails closed: the console log, the result bundle (raw, zstd-decompressed and every xcresulttool
# export) and the staged output are scanned for the credential values. Any hit, any missing,
# empty or unparseable export, any decompress/find/read failure fails the run (exit 3), and
# nothing is published.
set +x
set -euo pipefail
umask 077

die() { echo "uat: $*" >&2; exit 1; }
abspath() { if [[ "$1" == /* ]]; then printf '%s\n' "$1"; else printf '%s\n' "$caller_pwd/$1"; fi; }
# Refuses a symlink in any existing component of an absolute path. The path is split literally
# (`read -d /`), so no component is word-split or glob-expanded.
reject_symlinks() {
  local prefix="" part
  while IFS= read -r -d / part; do
    [[ -n "$part" ]] || continue
    prefix="$prefix/$part"
    [[ ! -L "$prefix" ]] || die "$2 must not contain a symlink ($prefix)"
  done < <(printf '%s/' "${1#/}")
}

# Backend-side revocation check: the app (UAT configuration) appends every receipt device token
# (token ID and bearer) it stores to "$tmp/device-tokens" (0600). Each must now be rejected with
# 401 (`device_token_revoked`) by the hestia serving this run, on the read route that accepted it
# during the run (Review receipts, 12): https to the pinned loopback origin, TLS trusted only
# through the devstack CA, no proxy, no redirect followed. If any token is not revoked, the wrapper
# POSTs hestia's device self-revoke endpoint (`{"token_id": ...}` with that token as Bearer), then
# re-checks; the run still fails with exit 4 because the app failed to revoke. A token goes only
# into the request header, never into argv or output.
verify_revoked() {
  python3 -I - "$tmp/device-tokens" "$BASE_URL" "$CA_CERT" <<'PY'
import http.client, json, os, ssl, stat, sys
from urllib.parse import urlsplit
path, base, ca = sys.argv[1:]

def unconfirmed(reason):
    print(f"uat: cleanup UNCONFIRMED: {reason}", file=sys.stderr)
    sys.exit(1)

try:
    info = os.lstat(path)
except OSError:
    unconfirmed("the app handed out no receipt device token")
if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
    unconfirmed("the device-token handoff file is not a private regular file")
entries = {}
with open(path, encoding="utf-8") as fh:
    for raw_line in fh:
        line = raw_line.strip()
        if not line:
            continue
        if "\t" in line:
            token_id, token = line.split("\t", 1)
            token_id = token_id.strip() or None
            token = token.strip()
        else:
            token_id, token = None, line
        if token and (token not in entries or entries[token] is None):
            entries[token] = token_id
tokens = sorted(entries.items())
if not tokens:
    unconfirmed("the app handed out no receipt device token")
parts = urlsplit(base)
context = ssl.create_default_context(cafile=ca)

def post_json(route, body_obj, token):
    port = 443 if parts.port is None else parts.port
    connection = http.client.HTTPSConnection(parts.hostname, port, context=context, timeout=15)
    try:
        connection.request("POST", route, body=json.dumps(body_obj),
                           headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        response = connection.getresponse()
        status = response.status
        raw = response.read(16 * 1024)
        return status, raw
    finally:
        connection.close()

# Only hestia's own token-specific answer proves revocation: a generic 401 (another proxy or
# server, an unknown token) does not. Accept hestia's flat {"error": "<code>"}, a top-level
# "code", and the nested v2 {"error": {"code": ...}} envelope.
def error_code(raw):
    try:
        payload = json.loads(raw)
    except ValueError:
        payload = None
    if not isinstance(payload, dict):
        return None
    error = payload.get("error")
    if isinstance(error, str):
        return error
    if isinstance(error, dict):
        return error.get("code")
    return payload.get("code")

def check_revoked(index, token):
    try:
        status, raw = post_json("/api/budget/receipts/list", {}, token)
    except (OSError, ssl.SSLError, http.client.HTTPException) as error:
        return False, f"device token {index}: request failed ({type(error).__name__})"
    if status != 401:
        return False, f"device token {index}: hestia answered {status}, not 401"
    if error_code(raw) != "device_token_revoked":
        return False, f"device token {index}: 401 without device_token_revoked"
    return True, ""

def wrapper_revoke(token_id, token):
    if not token_id:
        return "no token_id recorded"
    try:
        status, _ = post_json("/api/budget/receipts/device-token/revoke", {"token_id": token_id}, token)
    except (OSError, ssl.SSLError, http.client.HTTPException) as error:
        return f"revoke request failed ({type(error).__name__})"
    if status != 200:
        return f"revoke answered {status}, not 200"
    return None

wrapper_revoked = 0
failed = []
for index, (token, token_id) in enumerate(tokens, 1):
    ok, reason = check_revoked(index, token)
    if ok:
        continue
    revoke_err = wrapper_revoke(token_id, token)
    if revoke_err is None:
        recheck_ok, _ = check_revoked(index, token)
        if recheck_ok:
            wrapper_revoked += 1
            continue
        failed.append(f"{reason}; wrapper revoke succeeded but re-check failed")
    else:
        failed.append(f"{reason}; wrapper {revoke_err}")

if failed:
    detail = "; ".join(failed)
    if wrapper_revoked:
        detail = f"wrapper revoked {wrapper_revoked} token(s); {detail}"
    unconfirmed(f"{detail}; revoke stale device tokens manually in the devstack DB")
if wrapper_revoked:
    unconfirmed(f"app did not revoke; wrapper revoked {wrapper_revoked} token(s)")
print(f"uat: cleanup confirmed: hestia reports all {len(tokens)} device token(s) of this run revoked")
PY
}

# Server-side session revocation check: hestia persists a row in auth_session_revocations when
# /api/logout revokes a v2 session. In the UAT build the app records this run's session jti(s)
# (the id only, never the session token) to "$tmp/session-jtis" (0600). Validate every jti
# against the strict 22-char base64url charset, open the devstack DB strictly read-only, and
# confirm a row exists matching jti = ?, username = ?, and revoked_at >= run_started - 5s for
# every recorded session of this run. Never prints the username or any token and never writes
# to the DB.
verify_session_revoked() {
  python3 -I - "$tmp/session-jtis" "$snapshot" "$DEVSTACK_DB" "$run_started" <<'PY'
import math, os, pathlib, re, sqlite3, stat, sys
jti_path, creds_path, db_path, start_raw = sys.argv[1:]
JTI_RE = re.compile(r"\A[A-Za-z0-9_-]{22}\Z")

def unconfirmed(reason):
    print(f"uat: cleanup UNCONFIRMED: {reason}", file=sys.stderr)
    sys.exit(1)

try:
    start = float(start_raw)
except ValueError:
    unconfirmed("session revocation not recorded")
if not math.isfinite(start):
    unconfirmed("session revocation not recorded")

try:
    jti_info = os.lstat(jti_path)
except OSError:
    unconfirmed("the app recorded no session jti")
if not stat.S_ISREG(jti_info.st_mode) or jti_info.st_uid != os.getuid() or stat.S_IMODE(jti_info.st_mode) != 0o600:
    unconfirmed("the session jti handoff file is not a private regular file")

jtis = []
seen_jtis = set()
try:
    with open(jti_path, encoding="utf-8") as fh:
        for raw_line in fh:
            line = raw_line.rstrip("\r\n")
            if not line:
                continue
            if not JTI_RE.fullmatch(line):
                unconfirmed("the session jti handoff file contains an invalid jti")
            if line not in seen_jtis:
                seen_jtis.add(line)
                jtis.append(line)
except (OSError, UnicodeDecodeError):
    unconfirmed("the session jti handoff file is unreadable")
if not jtis:
    unconfirmed("the app recorded no session jti")

try:
    creds_info = os.lstat(creds_path)
except OSError:
    unconfirmed("session revocation not recorded")
if not stat.S_ISREG(creds_info.st_mode) or creds_info.st_uid != os.getuid() or stat.S_IMODE(creds_info.st_mode) != 0o600:
    unconfirmed("session revocation not recorded")

values = {}
try:
    with open(creds_path, encoding="utf-8") as fh:
        for line in fh.read().splitlines():
            key, sep, value = line.partition("=")
            if sep:
                values[key.strip()] = value.strip()
except (OSError, UnicodeDecodeError):
    unconfirmed("session revocation not recorded")
user = values.get("HESTIA_USER", "")
if not user:
    unconfirmed("session revocation not recorded")

if not os.path.isabs(db_path):
    unconfirmed("session revocation not recorded")
prefix = ""
info = None
for part in pathlib.PurePosixPath(db_path).parts:
    if part == "/":
        prefix = "/"
        continue
    prefix = os.path.join(prefix, part) if prefix else part
    try:
        info = os.lstat(prefix)
    except OSError:
        unconfirmed("session revocation not recorded")
    if stat.S_ISLNK(info.st_mode):
        unconfirmed("session revocation not recorded")
if info is None or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
    unconfirmed("session revocation not recorded")

uri = pathlib.Path(db_path).as_uri() + "?mode=ro"
conn = None
try:
    conn = sqlite3.connect(uri, uri=True, timeout=5.0)
    for jti in jtis:
        row = conn.execute(
            "SELECT 1 FROM auth_session_revocations WHERE jti = ? AND username = ? AND revoked_at >= ? LIMIT 1",
            (jti, user, start - 5.0),
        ).fetchone()
        if row is None:
            unconfirmed("session revocation not recorded for this run's jti")
except sqlite3.Error:
    unconfirmed("session revocation not recorded")
finally:
    if conn is not None:
        conn.close()
print(f"uat: cleanup confirmed: hestia recorded jti-bound session revocation for {len(jtis)} session(s) of this run")
PY
}

# The walk arms the devstack's alarm, and hestia keeps the mode. The app can show an old state or
# none, so read the mode from the DB (read-only). An older hestia without the table has no alarm.
verify_alarm_disarmed() {
  python3 -I - "$DEVSTACK_DB" <<'PY'
import os, pathlib, sqlite3, stat, sys
db_path = sys.argv[1]
if not os.path.isabs(db_path):
    sys.exit("uat: FAILED: could not read the devstack's alarm mode")
prefix = ""
info = None
for part in pathlib.PurePosixPath(db_path).parts:
    if part == "/":
        prefix = "/"
        continue
    prefix = os.path.join(prefix, part) if prefix else part
    try:
        info = os.lstat(prefix)
    except OSError:
        sys.exit("uat: FAILED: could not read the devstack's alarm mode")
    if stat.S_ISLNK(info.st_mode):
        sys.exit("uat: FAILED: devstack database path contains a symlink")
if info is None or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
    sys.exit("uat: FAILED: could not read the devstack's alarm mode")

conn = None
try:
    conn = sqlite3.connect(pathlib.Path(db_path).as_uri() + "?mode=ro", uri=True, timeout=5.0)
    table = conn.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'alarm_mode'").fetchone()
    row = conn.execute("SELECT mode FROM alarm_mode").fetchone() if table else None
except (sqlite3.Error, ValueError):
    sys.exit("uat: FAILED: could not read the devstack's alarm mode")
finally:
    if conn is not None:
        conn.close()
if row is not None and row[0] == "armed":
    sys.exit("uat: FAILED: the devstack's alarm is armed; disarm it (scripts/uat-alarm/uatctl.sh seed mode disarmed)")
PY
}

verify_cleanup() {
  local ok=0
  verify_revoked || ok=1
  verify_session_revoked || ok=1
  return "$ok"
}

if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

caller_pwd="$PWD"
cd "$(dirname "$0")/.."

# SHA-256 of the synthetic fixture user that scripts/devstack/seed_budget.py seeds (TEST_USER);
# the app's UAT seam checks the same digest (Vesta/Services/UATSeam.swift).
FIXTURE_USER_SHA256="64f6e176f2fa663110c0a452387227222a25c46c9d8814fb915c18243f79fdd3"

UDID="${UAT_DEVICE_UDID:-}"
CREDS="${UAT_CREDENTIALS_FILE:-}"
OUT="${UAT_OUT_DIR:-}"
BASE_URL="${UAT_BASE_URL:-https://127.0.0.1:8443}"
CA_CERT="${UAT_CA_CERT:-}"
DEVSTACK_DB="${UAT_DEVSTACK_DB:-$HOME/uat/vesta-dev/data/hestia.db}"
KEEP_BUNDLE="${UAT_RESULT_BUNDLE:-}"
SCAN_CONTEXT="${UAT_SCAN_CONTEXT:-0}"
APPEARANCE="${UAT_APPEARANCE:-light}"
ALARM_PLAN="${UAT_ALARM_PLAN:-}"
ALARM_CONTROL_DIR="${UAT_ALARM_CONTROL_DIR:-}"

# --- Inputs -------------------------------------------------------------------------------

[[ "$UDID" =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] \
  || die "set UAT_DEVICE_UDID to a concrete simulator UDID (see 'xcrun simctl list devices')"
[[ "$APPEARANCE" == light || "$APPEARANCE" == dark ]] || die "UAT_APPEARANCE must be light or dark"
[[ -z "${UAT_RESET:-}" || "${UAT_RESET}" == 1 ]] \
  || die "UAT_RESET=0 is not supported: every run erases its simulator (docs/UAT.md)"
if [[ -n "$ALARM_PLAN" ]]; then
  case "$ALARM_PLAN" in
    main|refusals|expiry|all) ;;
    *) die "UAT_ALARM_PLAN must be main, refusals, expiry, or all" ;;
  esac
  [[ -n "$ALARM_CONTROL_DIR" ]] || die "UAT_ALARM_PLAN requires UAT_ALARM_CONTROL_DIR"
  ALARM_CONTROL_DIR="$(abspath "$ALARM_CONTROL_DIR")"
  reject_symlinks "$ALARM_CONTROL_DIR" UAT_ALARM_CONTROL_DIR
  [[ -d "$ALARM_CONTROL_DIR" && ! -L "$ALARM_CONTROL_DIR" ]] \
    || die "UAT_ALARM_CONTROL_DIR must be an existing directory (not a symlink)"
  [[ "$(stat -f %u "$ALARM_CONTROL_DIR")" == "$(id -u)" ]] \
    || die "UAT_ALARM_CONTROL_DIR must be owned by you"
  [[ "$(stat -f %Lp "$ALARM_CONTROL_DIR")" == 700 ]] \
    || die "UAT_ALARM_CONTROL_DIR must have mode 0700"
elif [[ -n "$ALARM_CONTROL_DIR" ]]; then
  die "UAT_ALARM_CONTROL_DIR requires UAT_ALARM_PLAN"
fi
for tool in zstd python3 openssl curl xxd; do
  command -v "$tool" >/dev/null || die "$tool is required"
done

[[ -n "$CREDS" ]] || die "set UAT_CREDENTIALS_FILE"
CREDS="$(abspath "$CREDS")"
[[ -f "$CREDS" && ! -L "$CREDS" ]] || die "UAT_CREDENTIALS_FILE must be a regular file (not a symlink)"
[[ "$(stat -f %u "$CREDS")" == "$(id -u)" ]] || die "UAT_CREDENTIALS_FILE must be owned by you"
[[ "$(stat -f %Lp "$CREDS")" == 600 ]] || die "UAT_CREDENTIALS_FILE must have mode 0600"

[[ -n "$OUT" ]] || die "set UAT_OUT_DIR"
OUT="$(abspath "$OUT")"
reject_symlinks "$OUT" UAT_OUT_DIR
if [[ -e "$OUT" ]]; then
  [[ -d "$OUT" && -O "$OUT" ]] || die "UAT_OUT_DIR must be a directory you own"
  if compgen -G "$OUT/*-ios.png" >/dev/null || [[ -e "$OUT/skipped-ios.txt" || -e "$OUT/alarm-report-ios.txt" ]]; then
    die "UAT_OUT_DIR already holds iOS output; use an empty directory"
  fi
fi

[[ -n "$CA_CERT" ]] || die "set UAT_CA_CERT to the devstack CA"
CA_CERT="$(abspath "$CA_CERT")"
[[ -f "$CA_CERT" && -r "$CA_CERT" ]] || die "UAT_CA_CERT is not a readable file"
DEVSTACK_DB="$(abspath "$DEVSTACK_DB")"
reject_symlinks "$DEVSTACK_DB" UAT_DEVSTACK_DB
[[ -f "$DEVSTACK_DB" && ! -L "$DEVSTACK_DB" ]] || die "UAT_DEVSTACK_DB must be a regular file (not a symlink)"
[[ "$(stat -f %u "$DEVSTACK_DB")" == "$(id -u)" ]] || die "UAT_DEVSTACK_DB must be owned by you"
[[ -r "$DEVSTACK_DB" ]] || die "UAT_DEVSTACK_DB is not readable"
[[ -d Vesta.xcodeproj ]] || die "Vesta.xcodeproj missing; run 'make setup' (or use 'make uat')"

if [[ -n "$KEEP_BUNDLE" ]]; then
  KEEP_BUNDLE="$(abspath "$KEEP_BUNDLE")"
  [[ "$KEEP_BUNDLE" == *.xcresult ]] || die "UAT_RESULT_BUNDLE must end in .xcresult"
  [[ ! -e "$KEEP_BUNDLE" && ! -L "$KEEP_BUNDLE" ]] || die "UAT_RESULT_BUNDLE already exists; give a new path"
  [[ -d "$(dirname "$KEEP_BUNDLE")" && -O "$(dirname "$KEEP_BUNDLE")" ]] \
    || die "UAT_RESULT_BUNDLE's parent must be an existing directory you own"
  reject_symlinks "$(dirname "$KEEP_BUNDLE")" UAT_RESULT_BUNDLE
fi

# Credentials only ever go to this machine, over TLS pinned to the devstack CA: https to a
# literal loopback IP (the devstack's certificate carries 127.0.0.1 and ::1 SANs).
python3 -I - "$BASE_URL" <<'PY' || die "UAT_BASE_URL rejected (see docs/UAT.md, Credential rule)"
import ipaddress, sys
from urllib.parse import urlsplit

def reject(reason):
    print(f"uat: {reason}", file=sys.stderr)
    sys.exit(1)

url = sys.argv[1]
if any(ord(c) <= 0x20 or ord(c) == 0x7F for c in url):
    reject("UAT_BASE_URL contains whitespace or control characters")
parts = urlsplit(url)
if parts.scheme != "https":
    reject("UAT_BASE_URL must be https")
if url != f"{parts.scheme}://{parts.netloc}" or "@" in parts.netloc:
    reject("UAT_BASE_URL must be an origin (no user info, path, query or fragment)")
try:
    port = parts.port
except ValueError:
    reject("UAT_BASE_URL has an invalid port")
if port == 0:
    reject("UAT_BASE_URL must not use port 0")
try:
    ip = ipaddress.ip_address(parts.hostname or "")
except ValueError:
    reject(f"UAT_BASE_URL host must be a literal loopback IP, not a name (got '{parts.hostname}')")
if not ip.is_loopback:
    reject(f"UAT_BASE_URL host must be loopback (got '{parts.hostname}')")
PY

# --- Run-owned state: lock, temp dir, snapshot, handshake, simulator ------------------------

lock_root="/tmp/vesta-sim-$(id -u)"  # shared with e2e-receipts.sh: one run per simulator
mkdir -p "$lock_root"
[[ -O "$lock_root" && ! -L "$lock_root" ]] || die "$lock_root is not a directory owned by you"
lock="$lock_root/$UDID.lock"
lock_owned=0
tmp=""
device_owned=0
run_started=""
revocation_checked=0

cleanup() {
  local rc=$? keep_lock=0
  set +e
  if [[ -n "$run_started" && "$revocation_checked" == 0 ]]; then
    revocation_checked=1
    verify_alarm_disarmed || [[ "$rc" != 0 ]] || rc=1
    verify_cleanup || rc=4
  fi
  if [[ "$device_owned" == 1 ]]; then
    # Erase on the way out, failed run or not: no session, keychain or app data survives.
    xcrun simctl shutdown "$UDID" >/dev/null 2>&1
    if ! xcrun simctl erase "$UDID"; then
      echo "uat: could NOT erase $UDID; erase it by hand, then remove $lock" >&2
      rc=5
      keep_lock=1
    fi
  fi
  # Only the temp dir this run created (snapshot, handshake, staging, log, bundle).
  if [[ -n "$tmp" && -d "$tmp" ]]; then rm -rf "$tmp"; fi
  # The lock goes last, and stays if the simulator could not be erased.
  if [[ "$lock_owned" == 1 && "$keep_lock" == 0 ]]; then rm -rf "$lock"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

if ! mkdir "$lock" 2>/dev/null; then
  holder="$(cat "$lock/pid" 2>/dev/null || true)"
  if [[ -n "$holder" ]] && ! kill -0 "$holder" 2>/dev/null; then
    die "stale lock $lock (pid $holder is gone); remove it and retry"
  fi
  die "another UAT or E2E run holds $UDID (lock $lock)"
fi
lock_owned=1
echo "$$" > "$lock/pid"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/vesta-uat.XXXXXX")"
stage="$tmp/stage"
mkdir "$stage"

# One private snapshot of the credentials, used for both the sign-in and the scan.
snapshot="$tmp/credentials"
cp "$CREDS" "$snapshot"
chmod 600 "$snapshot"
python3 -I - "$snapshot" "$FIXTURE_USER_SHA256" <<'PY' \
  || die "UAT_CREDENTIALS_FILE is not the devstack's synthetic fixture account (docs/UAT.md)"
import hashlib, sys
values = {}
with open(sys.argv[1], encoding="utf-8") as fh:
    for line in fh.read().splitlines():
        key, sep, value = line.partition("=")
        if sep:
            values[key.strip()] = value.strip()
user, password = values.get("HESTIA_USER", ""), values.get("HESTIA_PASSWORD", "")
sys.exit(0 if user and password and hashlib.sha256(user.encode()).hexdigest() == sys.argv[2] else 1)
PY

ca_der="$tmp/ca.der"
openssl x509 -in "$CA_CERT" -outform der -out "$ca_der" 2>/dev/null || die "UAT_CA_CERT is not a PEM certificate"

# One-time run token: in the runner's environment and in a 0600 handshake file that also names
# every path the run may use. The test refuses to launch the app without a match, and the app
# (UAT configuration) refuses to start without one; so the scheme can't run outside this script.
run_token="$(openssl rand -hex 32)"
handshake="$tmp/handshake"
printf 'token=%s\nbase_url=%s\nstage=%s\ncredentials=%s\nca=%s\n' \
  "$run_token" "$BASE_URL" "$stage" "$snapshot" "$ca_der" >"$handshake"
if [[ -n "$ALARM_PLAN" ]]; then
  printf 'alarm_plan=%s\nalarm_control=%s\n' "$ALARM_PLAN" "$ALARM_CONTROL_DIR" >>"$handshake"
fi
chmod 600 "$handshake"

state="$(xcrun simctl list devices -j | python3 -I -c '
import json, sys
udid = sys.argv[1].upper()
for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["udid"].upper() == udid:
            print(d["state"]); sys.exit(0)
print("missing")' "$UDID")"
case "$state" in
  Shutdown) ;;
  missing) die "no simulator with UDID $UDID" ;;
  *) die "simulator $UDID is '$state'; the run erases its simulator, so give a dedicated, Shutdown one" ;;
esac
# The device was Shutdown and is now this run's: from here the trap shuts it down and erases it.
device_owned=1
xcrun simctl erase "$UDID" || die "could not erase $UDID"
xcrun simctl boot "$UDID" || die "could not boot $UDID"
xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl ui "$UDID" appearance "$APPEARANCE" || die "could not set the $APPEARANCE appearance"
xcrun simctl keychain "$UDID" add-root-cert "$CA_CERT"

# Pre-flight: the origin answers hestia's public features probe with 200, over TLS trusted only
# through the devstack CA (a devstack-only marker: only the devstack holds that CA's key), with
# no proxy and no redirect followed. The test repeats this probe from inside the simulator.
probe="$tmp/probe.json"
code="$(curl -q -sS --noproxy '*' --max-time 10 --proto '=https' --max-redirs 0 --cacert "$CA_CERT" \
  -o "$probe" -w '%{http_code}' "$BASE_URL/api/auth/features")" \
  || die "$BASE_URL is not reachable through the devstack CA (devstack.sh status / tls-up)"
[[ "$code" == 200 ]] || die "$BASE_URL answered $code to the devstack probe"
python3 -I -c 'import json, sys; sys.exit(0 if "auth_contract" in json.load(open(sys.argv[1])) else 1)' "$probe" \
  || die "$BASE_URL did not answer like the devstack"

# One xcodebuild at a time on this shared host.
while pgrep -x xcodebuild >/dev/null; do
  echo "uat: waiting for another xcodebuild to finish…"
  sleep 15
done

result="$tmp/uat.xcresult"
console="$tmp/console.log"

test_target="VestaUATTests/VestaUATFlowTests"
if [[ -n "$ALARM_PLAN" ]]; then
  test_target="VestaUATTests/VestaAlarmUATTests"
fi
echo "uat: running $test_target on $UDID against $BASE_URL"
echo "uat: xcodebuild output is shown after the credential scan; output is published to $OUT only then"
run_started="$(date +%s)"
# Allowlisted environment: nothing the caller exported (secrets, other TEST_RUNNER_*) reaches the
# build or the runner. xcodebuild forwards TEST_RUNNER_* to the runner without the prefix; the
# runner gets only the token and the handshake file, and reads every other path from that file.
set +e
env -i \
  PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
  LANG=en_US.UTF-8 ${DEVELOPER_DIR:+"DEVELOPER_DIR=$DEVELOPER_DIR"} \
  TEST_RUNNER_UAT_RUN_TOKEN="$run_token" \
  TEST_RUNNER_UAT_HANDSHAKE_FILE="$handshake" \
  xcodebuild test \
    -project Vesta.xcodeproj -scheme VestaUAT \
    -destination "platform=iOS Simulator,id=$UDID" \
    -only-testing:"$test_target" \
    -resultBundlePath "$result" -collect-test-diagnostics never \
    -skipPackagePluginValidation -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    >"$console" 2>&1
status=$?
set -e

# Before anything else (and before the trap erases the simulator): the run's pairing and session are revoked.
revocation_checked=1
verify_alarm_disarmed || [[ "$status" != 0 ]] || status=1
verify_cleanup || { echo "uat: FAILED: cleanup UNCONFIRMED" >&2; exit 4; }

# --- Fail-closed credential scan -------------------------------------------------------------

scan="$tmp/scan"
mkdir -p "$scan/raw"
scan_errors=()
xr() { xcrun xcresulttool "$@" --path "$result" 2>>"$scan/xcresulttool-errors.txt"; }
# An export must exist, parse, and carry the fields its kind always has, so `null` or `{}` fail:
# summary: a result and >= 1 test; tests: test nodes; activities / test-details: this run's test
# identifier and its runs; content-availability: test results, diagnostics and the action log;
# anything else (logs): a non-empty object.
require_json() {
  python3 -I - "$1" "$2" "${3:-}" 2>/dev/null <<'PY' || scan_errors+=("$2 export missing, empty or incomplete")
import json, sys
path, kind, test_id = sys.argv[1:]
with open(path) as fh:
    data = json.load(fh)
ok = isinstance(data, dict) and bool(data)
if kind == "summary":
    ok = ok and isinstance(data.get("result"), str) and bool(data["result"]) \
        and isinstance(data.get("totalTestCount"), int) and data["totalTestCount"] >= 1
elif kind in ("activities", "test-details"):
    ok = ok and data.get("testIdentifier") == test_id and isinstance(data.get("testRuns"), list) \
        and bool(data["testRuns"])
elif kind == "content-availability":
    logs = data.get("logs")
    ok = ok and data.get("hasTestResults") is True and data.get("hasDiagnostics") is True \
        and isinstance(logs, list) and "action" in logs
elif kind == "tests":
    ok = ok and isinstance(data.get("testNodes"), list) and bool(data["testNodes"])
sys.exit(0 if ok else 1)
PY
}

if [[ ! -d "$result" ]]; then
  scan_errors+=("no result bundle")
else
  if xr get content-availability >"$scan/availability.json"; then
    require_json "$scan/availability.json" content-availability
    if ! python3 -I - "$scan/availability.json" >"$scan/logs.txt" <<'PY'; then
import json, sys
info = json.load(open(sys.argv[1]))
logs = info.get("logs")
if not info.get("hasTestResults") or not info.get("hasDiagnostics") or not isinstance(logs, list) \
        or "action" not in logs:
    sys.exit(1)
print("\n".join(logs))
PY
      scan_errors+=("result bundle lacks test results, diagnostics or the action log")
    else
      while IFS= read -r type; do
        if xr get log --type "$type" >"$scan/log-$type.json"; then
          require_json "$scan/log-$type.json" "$type log"
        else
          scan_errors+=("$type log export failed")
        fi
      done <"$scan/logs.txt"
    fi
  else
    scan_errors+=("content-availability export failed")
  fi
  for what in summary tests; do
    if xr get test-results "$what" >"$scan/$what.json"; then
      require_json "$scan/$what.json" "$what"
    else
      scan_errors+=("$what export failed")
    fi
  done
  # Every attachment the manifest lists must have been exported (and so is scanned), and the
  # run must have at least one (its screenshots).
  if ! xr export attachments --output-path "$scan/attachments" >/dev/null \
      || ! python3 -I - "$scan/attachments" <<'PY'; then
import json, os, sys
root = sys.argv[1]
names = []
def walk(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "exportedFileName" and isinstance(value, str):
                names.append(value)
            else:
                walk(value)
    elif isinstance(node, list):
        for value in node:
            walk(value)
with open(os.path.join(root, "manifest.json")) as fh:
    walk(json.load(fh))
ok = bool(names) and all("/" not in n and os.path.isfile(os.path.join(root, n))
                         and not os.path.islink(os.path.join(root, n)) for n in names)
sys.exit(0 if ok else 1)
PY
    scan_errors+=("attachments export failed, lists none, or lists files that were not exported")
  fi
  if ! xr export diagnostics --output-path "$scan/diagnostics" >/dev/null \
      || [[ -z "$(find "$scan/diagnostics" -type f -print -quit)" ]]; then
    scan_errors+=("diagnostics export failed or is empty")
  fi
  if [[ -s "$scan/tests.json" ]] && python3 -I - "$scan/tests.json" >"$scan/test-ids.txt" <<'PY'; then
import json, sys
ids = []
def walk(nodes):
    for n in nodes:
        if n.get("nodeType") == "Test Case" and n.get("nodeIdentifier"):
            ids.append(n["nodeIdentifier"])
        walk(n.get("children", []))
walk(json.load(open(sys.argv[1])).get("testNodes", []))
if not ids:
    sys.exit(1)
print("\n".join(ids))
PY
    n=0
    while IFS= read -r test_id; do
      n=$((n + 1))
      for what in activities test-details; do
        if xr get test-results "$what" --test-id "$test_id" >"$scan/$what-$n.json"; then
          require_json "$scan/$what-$n.json" "$what" "$test_id"
        else
          scan_errors+=("$what export failed")
        fi
      done
    done <"$scan/test-ids.txt"
  else
    scan_errors+=("no test case in the result bundle")
  fi
  # The object store is zstd-compressed: every zstd frame must decompress (others are scanned raw).
  if find "$result" -type f -print0 >"$scan/bundle-files"; then
    while IFS= read -r -d '' f; do
      if ! header="$(head -c 4 "$f" | xxd -p)"; then
        scan_errors+=("could not read the header of $(basename "$f")")
      elif [[ "$header" == "28b52ffd" ]]; then
        zstd -q -d -c "$f" >"$scan/raw/$(basename "$f")" || scan_errors+=("zstd failed on $(basename "$f")")
      fi
    done <"$scan/bundle-files"
  else
    scan_errors+=("could not list the result bundle")
  fi
fi
# Staged output: plain files only, and at least one screenshot.
if ! stage_odd="$(find "$stage" -mindepth 1 \( ! -type f -o -type l \) -print)"; then
  scan_errors+=("could not list the staged output")
elif [[ -n "$stage_odd" ]]; then
  scan_errors+=("staged output holds something other than plain files")
fi
compgen -G "$stage/[0-9][0-9]-*-ios.png" >/dev/null || scan_errors+=("no screenshot was staged")
if [[ -n "$ALARM_PLAN" ]]; then
  [[ -f "$stage/skipped-ios.txt" && ! -L "$stage/skipped-ios.txt" ]] \
    || scan_errors+=("no skip report was staged")
  [[ -f "$stage/alarm-report-ios.txt" && ! -L "$stage/alarm-report-ios.txt" && -s "$stage/alarm-report-ios.txt" ]] \
    || scan_errors+=("no alarm check report was staged")
else
  [[ -f "$stage/skipped-ios.txt" && ! -L "$stage/skipped-ios.txt" && -s "$stage/skipped-ios.txt" ]] \
    || scan_errors+=("no skip report was staged")
fi

set +e
UAT_SCAN_CONTEXT="$SCAN_CONTEXT" python3 -I - "$snapshot" "$tmp/device-tokens" "$console" "$result" "$scan" "$stage" <<'PY'
import html, json, os, sys
from urllib.parse import quote

snapshot, device_tokens, *roots = sys.argv[1:]
values = {}
with open(snapshot, encoding="utf-8") as fh:
    for line in fh.read().splitlines():
        key, sep, value = line.partition("=")
        if sep and key.strip() in ("HESTIA_USER", "HESTIA_PASSWORD") and value.strip():
            values[key.strip()] = value.strip()
if len(values) != 2:
    print("uat: credential snapshot is incomplete; cannot verify the run", file=sys.stderr)
    sys.exit(2)
# The run's receipt device tokens are secrets too (verify_revoked already required the file).
tokens = set()
with open(device_tokens, encoding="utf-8") as fh:
    for raw_line in fh:
        line = raw_line.strip()
        if not line:
            continue
        token = line.split("\t", 1)[1].strip() if "\t" in line else line
        if token:
            tokens.add(token)
for index, token in enumerate(sorted(tokens), 1):
    values[f"DEVICE_TOKEN_{index}"] = token

needles = []
for key, value in values.items():
    for form in {value, json.dumps(value)[1:-1], html.escape(value), quote(value, safe="")}:
        for encoding in ("utf-8", "utf-16-le", "utf-16-be"):
            needles.append((key, form.encode(encoding)))
pad = max(len(n) for _, n in needles)

hits, errors = set(), []
def scan(path):
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError as error:
        errors.append(f"{path}: {error.strerror}")
        return 0
    for key, needle in needles:
        at = data.find(needle)
        if at < 0:
            continue
        hits.add((path, key))
        if os.environ.get("UAT_SCAN_CONTEXT") == "1":
            # Widen by the longest needle, mask, then trim the same amount: no value cut at a
            # window edge can survive partially.
            window = data[max(0, at - 120 - pad):at + len(needle) + 120 + pad]
            for _, other in sorted(needles, key=lambda kn: -len(kn[1])):
                window = window.replace(other, b"<masked>")
            window = window[pad:len(window) - pad] if len(window) > 2 * pad else b""
            text = window.decode("utf-8", "replace").encode("unicode_escape").decode("ascii")
            print(f"uat:   context: {text}", file=sys.stderr)
    return 1

def walk_error(error):
    errors.append(f"{error.filename}: {error.strerror}")

# Every category must contribute: console log, result bundle, exports, staged output.
for root in roots:
    count = 0
    if os.path.isfile(root):
        count = scan(root)
    elif os.path.isdir(root):
        for dirpath, _, files in os.walk(root, onerror=walk_error):
            for name in files:
                count += scan(os.path.join(dirpath, name))
    if count == 0:
        errors.append(f"{root}: nothing scanned")

for message in errors:
    print(f"uat: scan could not read {message}", file=sys.stderr)
for path, key in sorted(hits):
    print(f"uat: CREDENTIAL LEAK ({key}) in {path}", file=sys.stderr)
sys.exit(1 if hits or errors else 0)
PY
scan_status=$?
set -e

if [[ "$scan_status" != 0 || ${#scan_errors[@]} -gt 0 ]]; then
  for reason in "${scan_errors[@]+"${scan_errors[@]}"}"; do echo "uat: scan incomplete: $reason" >&2; done
  echo "uat: FAILED the credential scan; nothing was published, and the log, bundle and staged" >&2
  echo "uat: output are deleted unseen" >&2
  exit 3
fi
echo "uat: credential scan clean (console log, result bundle, exports, staged output)"

grep -E '^UAT: |error:|\*\* TEST|Test Case .*(passed|failed)|Executed [0-9]+ test' "$console" || true
if [[ "$status" != 0 ]]; then
  echo "uat: the run failed ($status); last lines of xcodebuild:"
  tail -n 60 "$console"
fi

# Publish only verified output, re-checking the destination now: no symlink in its path, a
# directory owned by this user, still without iOS output; every move checked and no-clobber.
reject_symlinks "$OUT" UAT_OUT_DIR
mkdir -p "$OUT"
reject_symlinks "$OUT" UAT_OUT_DIR
[[ -d "$OUT" && -O "$OUT" ]] || die "UAT_OUT_DIR is no longer a directory you own; nothing published"
if compgen -G "$OUT/*-ios.png" >/dev/null || [[ -e "$OUT/skipped-ios.txt" || -e "$OUT/alarm-report-ios.txt" ]]; then
  die "UAT_OUT_DIR gained iOS output during the run; nothing published"
fi
for f in "$stage"/*; do
  [[ -f "$f" && ! -L "$f" ]] || die "unexpected staged entry $(basename "$f"); publishing stopped"
  dest="$OUT/$(basename "$f")"
  [[ ! -e "$dest" && ! -L "$dest" ]] || die "$dest appeared during publishing; publishing stopped"
  mv -n "$f" "$dest" || die "could not publish $(basename "$f")"
  [[ -f "$dest" && ! -e "$f" ]] || die "could not publish $(basename "$f") (no-clobber)"
done

if [[ -n "$KEEP_BUNDLE" && -d "$result" ]]; then
  reject_symlinks "$(dirname "$KEEP_BUNDLE")" UAT_RESULT_BUNDLE
  [[ -O "$(dirname "$KEEP_BUNDLE")" && ! -e "$KEEP_BUNDLE" && ! -L "$KEEP_BUNDLE" ]] \
    || die "UAT_RESULT_BUNDLE's destination changed during the run; bundle not kept"
  mv -n "$result" "$KEEP_BUNDLE" && [[ -d "$KEEP_BUNDLE" && ! -e "$result" ]] \
    || die "could not keep the result bundle"
  echo "uat: kept the result bundle at $KEEP_BUNDLE (treat it as sensitive)"
fi

captured="$(find "$OUT" -maxdepth 1 -type f -name '[0-9][0-9]-*-ios.png' | wc -l | tr -d ' ')"
skipped=0
if [[ -s "$OUT/skipped-ios.txt" ]]; then skipped="$(wc -l <"$OUT/skipped-ios.txt" | tr -d ' ')"; fi
echo "uat: captured $captured, skipped $skipped (published to $OUT)"
if [[ -s "$OUT/alarm-report-ios.txt" ]]; then cat "$OUT/alarm-report-ios.txt"; fi
if [[ -s "$OUT/skipped-ios.txt" ]]; then cat "$OUT/skipped-ios.txt"; fi
exit "$status"
