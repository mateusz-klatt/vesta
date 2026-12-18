#!/bin/bash
# Opt-in live receipts E2E (VestaTests/LiveReceiptsE2ETests) against the LOCAL dev hestia
# (~/uat/vesta-dev devstack). See docs/UAT.md.
#
#   E2E_DEVICE_UDID       simulator UDID (required; a concrete UDID, never a name). It must be
#                         Shutdown: the run erases it before and after, so use a dedicated one.
#   E2E_CREDENTIALS_FILE  HESTIA_USER=… / HESTIA_PASSWORD=… of the devstack's synthetic fixture
#                         account (required): a regular file you own, mode 0600, never prompted or
#                         echoed. Snapshotted once into a private temp dir; only that path is passed.
#   E2E_CA_CERT           the devstack CA PEM (~/uat/vesta-dev/data/tls/ca.crt, required).
#   E2E_BASE_URL          default https://127.0.0.1:8443: https to a literal loopback IP only
#                         (127.0.0.0/8 or ::1); never `localhost`, never plain http, never prod.
#   E2E_SCAN_CONTEXT      1: print the masked surroundings of a credential-scan hit (debugging).
#
# Fails closed: the console log and result bundle (raw, zstd-decompressed and every xcresulttool
# export) are scanned for the credential values. Any hit, missing/unparseable export, or read/
# decompression failure fails the run (exit 3), and nothing from the run is printed or kept.
# Also fails unless xcresult reports exactly 1 passed test and 0 skipped for
# LiveReceiptsE2ETests/testDeviceExchangeParseConfirmDeleteUnpairLogout.
set +x
set -euo pipefail
umask 077

caller_pwd="$PWD"
cd "$(dirname "$0")/.."

die() { echo "e2e-receipts: $*" >&2; exit 1; }
abspath() { if [[ "$1" == /* ]]; then printf '%s\n' "$1"; else printf '%s\n' "$caller_pwd/$1"; fi; }

# SHA-256 of the synthetic fixture user that scripts/devstack/seed_budget.py seeds (TEST_USER);
# LiveReceiptsE2ETests checks the same digest via UATSeam.isFixtureUser.
FIXTURE_USER_SHA256="64f6e176f2fa663110c0a452387227222a25c46c9d8814fb915c18243f79fdd3"

UDID="${E2E_DEVICE_UDID:-}"
CREDS="${E2E_CREDENTIALS_FILE:-}"
BASE_URL="${E2E_BASE_URL:-https://127.0.0.1:8443}"
CA_CERT="${E2E_CA_CERT:-}"
SCAN_CONTEXT="${E2E_SCAN_CONTEXT:-0}"

# --- Inputs -------------------------------------------------------------------------------

[[ "$UDID" =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] \
  || die "set E2E_DEVICE_UDID to a concrete simulator UDID (see 'xcrun simctl list devices')"
[[ -z "${E2E_RESET:-}" || "${E2E_RESET}" == 1 ]] \
  || die "E2E_RESET=0 is not supported: every run erases its simulator (docs/UAT.md)"
for tool in zstd python3 openssl curl xxd xcodebuild; do
  command -v "$tool" >/dev/null || die "$tool is required"
done

[[ -n "$CREDS" ]] || die "set E2E_CREDENTIALS_FILE"
CREDS="$(abspath "$CREDS")"
[[ -f "$CREDS" && ! -L "$CREDS" ]] || die "E2E_CREDENTIALS_FILE must be a regular file (not a symlink)"
[[ "$(stat -f %u "$CREDS")" == "$(id -u)" ]] || die "E2E_CREDENTIALS_FILE must be owned by you"
[[ "$(stat -f %Lp "$CREDS")" == 600 ]] || die "E2E_CREDENTIALS_FILE must have mode 0600"

[[ -n "$CA_CERT" ]] || die "set E2E_CA_CERT to the devstack CA"
CA_CERT="$(abspath "$CA_CERT")"
[[ -f "$CA_CERT" && ! -L "$CA_CERT" && -r "$CA_CERT" ]] || die "E2E_CA_CERT is not a readable regular file"
[[ -d Vesta.xcodeproj ]] || die "Vesta.xcodeproj missing; run 'make setup' (or use 'make e2e-receipts')"

# Credentials only ever go to this machine, over TLS pinned to the devstack CA: https to a
# literal loopback IP (the devstack's certificate carries 127.0.0.1 and ::1 SANs).
python3 -I - "$BASE_URL" <<'PY' || die "E2E_BASE_URL rejected (https to a literal loopback IP only; see docs/UAT.md)"
import ipaddress, sys
from urllib.parse import urlsplit

def reject(reason):
    print(f"e2e-receipts: {reason}", file=sys.stderr)
    sys.exit(1)

url = sys.argv[1]
if any(ord(c) <= 0x20 or ord(c) == 0x7F for c in url):
    reject("E2E_BASE_URL contains whitespace or control characters")
parts = urlsplit(url)
if parts.scheme != "https":
    reject("E2E_BASE_URL must be https")
if url != f"{parts.scheme}://{parts.netloc}" or "@" in parts.netloc:
    reject("E2E_BASE_URL must be an origin (no user info, path, query or fragment)")
try:
    parts.port
except ValueError:
    reject("E2E_BASE_URL has an invalid port")
try:
    ip = ipaddress.ip_address(parts.hostname or "")
except ValueError:
    reject(f"E2E_BASE_URL host must be a literal loopback IP, not a name (got '{parts.hostname}')")
if not ip.is_loopback:
    reject(f"E2E_BASE_URL host must be loopback (got '{parts.hostname}')")
PY

# --- Run-owned state: lock, temp dir, snapshot, CA, probe ---------------------------------

lock_root="/tmp/vesta-sim-$(id -u)"  # shared with uat.sh: one run per simulator
mkdir -p "$lock_root"
[[ -O "$lock_root" && ! -L "$lock_root" ]] || die "$lock_root is not a directory owned by you"
lock="$lock_root/$UDID.lock"
lock_owned=0
tmp=""
device_owned=0

cleanup() {
  local rc=$? keep_lock=0
  set +e
  if [[ "$device_owned" == 1 ]]; then
    # Erase on the way out, failed run or not: no session, keychain or app data survives.
    xcrun simctl shutdown "$UDID" >/dev/null 2>&1
    if ! xcrun simctl erase "$UDID"; then
      echo "e2e-receipts: could NOT erase $UDID; erase it by hand, then remove $lock" >&2
      rc=5
      keep_lock=1
    fi
  fi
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
  die "another E2E or UAT run holds $UDID (lock $lock)"
fi
lock_owned=1
echo "$$" > "$lock/pid"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/vesta-e2e.XXXXXX")"

# One private snapshot of the credentials, used for both the sign-in and the scan.
snapshot="$tmp/credentials"
cp "$CREDS" "$snapshot"
chmod 600 "$snapshot"
python3 -I - "$snapshot" "$FIXTURE_USER_SHA256" <<'PY' \
  || die "E2E_CREDENTIALS_FILE is not the devstack's synthetic fixture account (docs/UAT.md)"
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
openssl x509 -in "$CA_CERT" -outform der -out "$ca_der" 2>/dev/null || die "E2E_CA_CERT is not a PEM certificate"
chmod 600 "$ca_der"

# Pre-flight: the origin answers hestia's public features probe with 200 and device_exchange,
# over TLS trusted only through the devstack CA, with no proxy and no redirect followed.
probe="$tmp/probe.json"
code="$(curl -sS --noproxy '*' --max-time 10 --proto '=https' --max-redirs 0 --cacert "$CA_CERT" \
  -o "$probe" -w '%{http_code}' "$BASE_URL/api/auth/features")" \
  || die "$BASE_URL is not reachable through the devstack CA (devstack.sh status / tls-up)"
[[ "$code" == 200 ]] || die "$BASE_URL answered $code to the devstack probe"
python3 -I -c '
import json, sys
data = json.load(open(sys.argv[1]))
features = data.get("features")
ok = "auth_contract" in data and isinstance(features, list) and "device_exchange" in features
sys.exit(0 if ok else 1)
' "$probe" || die "$BASE_URL did not answer like a devstack with device_exchange"

# --- Host-wide xcodebuild lock, simulator erase/boot & test run ---------------------------

while pgrep -x xcodebuild >/dev/null; do
  echo "e2e-receipts: waiting for another xcodebuild to finish…"
  sleep 20
done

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

result="$tmp/e2e-receipts.xcresult"
console="$tmp/console.log"

echo "e2e-receipts: running LiveReceiptsE2ETests on $UDID against $BASE_URL"
echo "e2e-receipts: xcodebuild output is shown only after the credential scan passes"
set +e
env -i \
  PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
  LANG=en_US.UTF-8 ${DEVELOPER_DIR:+"DEVELOPER_DIR=$DEVELOPER_DIR"} \
  TEST_RUNNER_VESTA_E2E_BASE_URL="$BASE_URL" \
  TEST_RUNNER_VESTA_E2E_CREDENTIALS_FILE="$snapshot" \
  TEST_RUNNER_VESTA_E2E_CA_CERT="$ca_der" \
  xcodebuild test \
    -project Vesta.xcodeproj -scheme Vesta \
    -destination "platform=iOS Simulator,id=$UDID" \
    -only-testing:VestaTests/LiveReceiptsE2ETests \
    -resultBundlePath "$result" \
    -skipPackagePluginValidation -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    >"$console" 2>&1
status=$?
set -e

xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true

# --- Fail-closed credential scan ----------------------------------------------------------

scan="$tmp/scan"
mkdir -p "$scan/raw"
scan_errors=()
xr() { xcrun xcresulttool "$@" --path "$result" 2>>"$scan/xcresulttool-errors.txt"; }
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
    manifest = json.load(fh)
if not isinstance(manifest, (list, dict)):
    sys.exit(1)
walk(manifest)
ok = all("/" not in n and os.path.isfile(os.path.join(root, n))
         and not os.path.islink(os.path.join(root, n)) for n in names)
sys.exit(0 if ok else 1)
PY
    scan_errors+=("attachments export failed, or lists files that were not exported")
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

set +e
E2E_SCAN_CONTEXT="$SCAN_CONTEXT" python3 -I - "$snapshot" "$console" "$result" "$scan" <<'PY'
import html, json, os, sys
from urllib.parse import quote

snapshot, *roots = sys.argv[1:]
values = {}
with open(snapshot, encoding="utf-8") as fh:
    for line in fh.read().splitlines():
        key, sep, value = line.partition("=")
        if sep and key.strip() in ("HESTIA_USER", "HESTIA_PASSWORD") and value.strip():
            values[key.strip()] = value.strip()
if len(values) != 2:
    print("e2e-receipts: credential snapshot is incomplete; cannot verify the run", file=sys.stderr)
    sys.exit(2)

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
        if os.environ.get("E2E_SCAN_CONTEXT") == "1":
            window = data[max(0, at - 120 - pad):at + len(needle) + 120 + pad]
            for _, other in sorted(needles, key=lambda kn: -len(kn[1])):
                window = window.replace(other, b"<masked>")
            window = window[pad:len(window) - pad] if len(window) > 2 * pad else b""
            text = window.decode("utf-8", "replace").encode("unicode_escape").decode("ascii")
            print(f"e2e-receipts:   context: {text}", file=sys.stderr)
    return 1

def walk_error(error):
    errors.append(f"{error.filename}: {error.strerror}")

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
    print(f"e2e-receipts: scan could not read {message}", file=sys.stderr)
for path, key in sorted(hits):
    print(f"e2e-receipts: CREDENTIAL LEAK ({key}) in {path}", file=sys.stderr)
sys.exit(1 if hits or errors else 0)
PY
scan_status=$?
set -e

if [[ "$scan_status" != 0 || ${#scan_errors[@]} -gt 0 ]]; then
  for reason in "${scan_errors[@]+"${scan_errors[@]}"}"; do echo "e2e-receipts: scan incomplete: $reason" >&2; done
  echo "e2e-receipts: FAILED the credential scan; nothing was published, and the log and bundle are deleted unseen" >&2
  exit 3
fi
echo "e2e-receipts: credential scan clean (console log, result bundle, exports)"

# Verify from xcresult that the exact E2E test passed (passed=1, skipped=0, failed=0).
set +e
python3 -I - "$scan/summary.json" "$scan/tests.json" "$scan/test-details-1.json" <<'PY'
import json, sys

summary_path, tests_path, details_path = sys.argv[1:]
expected_test = "LiveReceiptsE2ETests/testDeviceExchangeParseConfirmDeleteUnpairLogout"

with open(summary_path) as fh:
    summary = json.load(fh)
with open(tests_path) as fh:
    tests = json.load(fh)
with open(details_path) as fh:
    details = json.load(fh)

cases = []
def walk(nodes):
    for node in nodes:
        if node.get("nodeType") == "Test Case":
            cases.append((node.get("nodeIdentifier", ""), node.get("result")))
        walk(node.get("children", []))
walk(tests.get("testNodes", []))

errors = []
if summary.get("result") != "Passed":
    errors.append(f"summary result={summary.get('result')!r}")
if summary.get("totalTestCount") != 1:
    errors.append(f"totalTestCount={summary.get('totalTestCount')!r}")
if summary.get("passedTests") != 1:
    errors.append(f"passedTests={summary.get('passedTests')!r}")
if summary.get("skippedTests") != 0:
    errors.append(f"skippedTests={summary.get('skippedTests')!r}")
if summary.get("failedTests") != 0:
    errors.append(f"failedTests={summary.get('failedTests')!r}")
if summary.get("expectedFailures") != 0:
    errors.append(f"expectedFailures={summary.get('expectedFailures')!r}")

if len(cases) != 1 or cases[0][0].rstrip("()") != expected_test or cases[0][1] != "Passed":
    errors.append(f"testNodes={cases!r}")
if details.get("testIdentifier", "").rstrip("()") != expected_test or details.get("testResult") != "Passed":
    errors.append(f"testDetails=({details.get('testIdentifier')!r}, {details.get('testResult')!r})")

if errors:
    print("e2e-receipts: FAILED result check: " + "; ".join(errors), file=sys.stderr)
    sys.exit(1)
PY
result_status=$?
set -e

if ! grep -E 'error:|\*\* TEST|Test Case .*(passed|failed|skipped)|Executed [0-9]+ test|LiveReceiptsE2ETests' "$console"; then
  echo "e2e-receipts: no summary lines matched in console log" >&2
  result_status=1
fi
if [[ "$status" != 0 || "$result_status" != 0 ]]; then
  echo "e2e-receipts: test run failed (xcodebuild=$status, xcresult=$result_status); last lines:" >&2
  tail -n 60 "$console" >&2
  if [[ "$status" != 0 ]]; then exit "$status"; fi
  exit 1
fi
