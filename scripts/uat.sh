#!/bin/bash
# Opt-in UAT flow (VestaUATTests, scheme VestaUAT, UAT build configuration) against the LOCAL
# dev hestia (~/uat/vesta-dev devstack). See docs/UAT.md.
#
#   UAT_DEVICE_UDID       simulator UDID (required; a concrete UDID, never a name). It must be
#                         Shutdown: the run erases it before and after, so use a dedicated one.
#   UAT_CREDENTIALS_FILE  HESTIA_USER=… / HESTIA_PASSWORD=… lines of the devstack's synthetic
#                         fixture account (required): a regular file you own, mode 0600. The run
#                         snapshots it once into its private temp dir; only that path is passed on.
#   UAT_OUT_DIR           host directory for NN-<screen>-ios.png + skipped-ios.txt (required; no
#                         symlink anywhere in the path, and no iOS output in it yet). Files are
#                         published there only after the credential scan passes.
#   UAT_BASE_URL          default https://localhost:8443. Loopback only: https to localhost,
#                         127.0.0.0/8 or ::1 (needs UAT_CA_CERT); http only to a loopback IP literal.
#   UAT_CA_CERT           the devstack CA (~/uat/vesta-dev/data/tls/ca.crt); required for https.
#                         The pre-flight probe trusts only this CA, and it is added to the simulator.
#   UAT_RESULT_BUNDLE     optional NEW path (must not exist) to keep the .xcresult after a clean scan
#   UAT_SCAN_CONTEXT      1: print the masked surroundings of a credential-scan hit (debugging)
#
# Fails closed: the console log, the result bundle (raw, zstd-decompressed, and every xcresulttool
# export it advertises) and the staged output are scanned for the credential values. Any hit, any
# export/decompress/parse failure or an unreadable file fails the run, and nothing is published.
set +x
set -euo pipefail
umask 077

caller_pwd="$PWD"
cd "$(dirname "$0")/.."

die() { echo "uat: $*" >&2; exit 1; }
abspath() { if [[ "$1" == /* ]]; then printf '%s\n' "$1"; else printf '%s\n' "$caller_pwd/$1"; fi; }
# Refuses a symlink in any existing component of an absolute path.
reject_symlinks() {
  local path="$1" prefix="" part
  local IFS=/
  for part in $path; do
    [[ -n "$part" ]] || continue
    prefix="$prefix/$part"
    [[ ! -L "$prefix" ]] || die "$2 must not contain a symlink ($prefix)"
  done
}

# SHA-256 of the synthetic fixture user that ~/uat/vesta-dev/seed_budget.py seeds (TEST_USER);
# the app's UAT seam checks the same digest (Vesta/Services/UATSeam.swift).
FIXTURE_USER_SHA256="64f6e176f2fa663110c0a452387227222a25c46c9d8814fb915c18243f79fdd3"
BUNDLE_ID="ie.klatt.vesta"

UDID="${UAT_DEVICE_UDID:-}"
CREDS="${UAT_CREDENTIALS_FILE:-}"
OUT="${UAT_OUT_DIR:-}"
BASE_URL="${UAT_BASE_URL:-https://localhost:8443}"
CA_CERT="${UAT_CA_CERT:-}"
KEEP_BUNDLE="${UAT_RESULT_BUNDLE:-}"
SCAN_CONTEXT="${UAT_SCAN_CONTEXT:-0}"

# --- Inputs -------------------------------------------------------------------------------

[[ "$UDID" =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] \
  || die "set UAT_DEVICE_UDID to a concrete simulator UDID (see 'xcrun simctl list devices')"
[[ -z "${UAT_RESET:-}" || "${UAT_RESET}" == 1 ]] \
  || die "UAT_RESET=0 is not supported: every run erases its simulator (docs/UAT.md)"
command -v zstd >/dev/null || die "zstd is required for the credential scan (brew install zstd)"
command -v python3 >/dev/null || die "python3 is required"

[[ -n "$CREDS" ]] || die "set UAT_CREDENTIALS_FILE"
CREDS="$(abspath "$CREDS")"
[[ -f "$CREDS" && ! -L "$CREDS" ]] || die "UAT_CREDENTIALS_FILE must be a regular file (not a symlink)"
[[ "$(stat -f %u "$CREDS")" == "$(id -u)" ]] || die "UAT_CREDENTIALS_FILE must be owned by you"
[[ "$(stat -f %Lp "$CREDS")" == 600 ]] || die "UAT_CREDENTIALS_FILE must have mode 0600"

[[ -n "$OUT" ]] || die "set UAT_OUT_DIR"
OUT="$(abspath "$OUT")"
reject_symlinks "$OUT" UAT_OUT_DIR
if [[ -e "$OUT" ]]; then
  [[ -d "$OUT" ]] || die "UAT_OUT_DIR is not a directory"
  if compgen -G "$OUT/*-ios.png" >/dev/null || [[ -e "$OUT/skipped-ios.txt" ]]; then
    die "UAT_OUT_DIR already holds iOS output; use an empty directory"
  fi
fi

if [[ -n "$CA_CERT" ]]; then
  CA_CERT="$(abspath "$CA_CERT")"
  [[ -f "$CA_CERT" && -r "$CA_CERT" ]] || die "UAT_CA_CERT is not a readable file"
fi
[[ -d Vesta.xcodeproj ]] || die "Vesta.xcodeproj missing; run 'make setup' (or use 'make uat')"

if [[ -n "$KEEP_BUNDLE" ]]; then
  KEEP_BUNDLE="$(abspath "$KEEP_BUNDLE")"
  [[ "$KEEP_BUNDLE" == *.xcresult ]] || die "UAT_RESULT_BUNDLE must end in .xcresult"
  [[ ! -e "$KEEP_BUNDLE" && ! -L "$KEEP_BUNDLE" ]] || die "UAT_RESULT_BUNDLE already exists; give a new path"
  [[ -d "$(dirname "$KEEP_BUNDLE")" ]] || die "UAT_RESULT_BUNDLE's parent directory does not exist"
  reject_symlinks "$(dirname "$KEEP_BUNDLE")" UAT_RESULT_BUNDLE
fi

# Credentials only ever go to this machine: the origin is parsed structurally and must be loopback.
python3 -I - "$BASE_URL" "${CA_CERT:+ca}" <<'PY' || die "UAT_BASE_URL rejected (see docs/UAT.md, Credential rule)"
import ipaddress, sys
from urllib.parse import urlsplit

def reject(reason):
    print(f"uat: {reason}", file=sys.stderr)
    sys.exit(1)

url, has_ca = sys.argv[1], sys.argv[2] == "ca"
if any(ord(c) <= 0x20 or ord(c) == 0x7F for c in url):
    reject("UAT_BASE_URL contains whitespace or control characters")
parts = urlsplit(url)
if parts.scheme not in ("https", "http"):
    reject("UAT_BASE_URL must be https (or http to a loopback IP literal)")
if url != f"{parts.scheme}://{parts.netloc}" or "@" in parts.netloc:
    reject("UAT_BASE_URL must be an origin (no user info, path, query or fragment)")
try:
    parts.port
except ValueError:
    reject("UAT_BASE_URL has an invalid port")
host = parts.hostname or ""
if host == "localhost":
    literal = False
else:
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        reject(f"UAT_BASE_URL host must be localhost or a loopback IP literal (got '{host}')")
    if not ip.is_loopback:
        reject(f"UAT_BASE_URL host must be loopback (got '{host}')")
    literal = True
if parts.scheme == "http" and not literal:
    reject("plain http is allowed only to a loopback IP literal (127.0.0.0/8 or ::1)")
if parts.scheme == "https" and not has_ca:
    reject("https needs UAT_CA_CERT (the devstack CA)")
PY

# --- Run-owned state: lock, temp dir, credential snapshot, simulator ------------------------

lock_root="/tmp/vesta-uat-$(id -u)"
mkdir -p "$lock_root"
[[ -O "$lock_root" && ! -L "$lock_root" ]] || die "$lock_root is not a directory owned by you"
lock="$lock_root/$UDID.lock"
lock_owned=0
tmp=""
booted_here=0

cleanup() {
  set +e
  if [[ "$booted_here" == 1 ]]; then
    # Erase on the way out too, failed run or not: no session, keychain or app data survives.
    xcrun simctl shutdown "$UDID" >/dev/null 2>&1
    xcrun simctl erase "$UDID" >/dev/null 2>&1 || echo "uat: could not erase $UDID; erase it by hand" >&2
  fi
  # Only the temp dir this run created (snapshot, staged output, log, bundle); never a caller path.
  if [[ -n "$tmp" && -d "$tmp" ]]; then rm -rf "$tmp"; fi
  if [[ "$lock_owned" == 1 ]]; then rm -rf "$lock"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

if ! mkdir "$lock" 2>/dev/null; then
  holder="$(cat "$lock/pid" 2>/dev/null || true)"
  if [[ -n "$holder" ]] && ! kill -0 "$holder" 2>/dev/null; then
    die "stale lock $lock (pid $holder is gone); remove it and retry"
  fi
  die "another UAT run holds $UDID (lock $lock)"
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
# Fresh device: no earlier app, session, keychain item or receipt pairing can be restored.
xcrun simctl erase "$UDID" || die "could not erase $UDID"
# Shutdown/erase ownership is claimed only after this run's own boot succeeds.
xcrun simctl boot "$UDID" || die "could not boot $UDID"
booted_here=1
xcrun simctl bootstatus "$UDID" -b >/dev/null
if [[ -n "$CA_CERT" ]]; then
  xcrun simctl keychain "$UDID" add-root-cert "$CA_CERT"
fi

# Pre-flight: the origin answers hestia's public features probe, over TLS trusted only through
# the devstack CA for https. The test repeats this probe from inside the simulator.
curl_args=(-sS --fail --noproxy '*' --max-time 10)
[[ -z "$CA_CERT" ]] || curl_args+=(--cacert "$CA_CERT")
curl "${curl_args[@]}" "$BASE_URL/api/auth/features" | python3 -I -c '
import json, sys
sys.exit(0 if "auth_contract" in json.load(sys.stdin) else 1)' \
  || die "$BASE_URL did not answer like the devstack (is it up? devstack.sh status)"

# One xcodebuild at a time on this shared host.
while pgrep -x xcodebuild >/dev/null; do
  echo "uat: waiting for another xcodebuild to finish…"
  sleep 15
done

result="$tmp/uat.xcresult"
console="$tmp/console.log"

echo "uat: running VestaUATTests on $UDID against $BASE_URL"
echo "uat: xcodebuild output is shown after the credential scan; output is published to $OUT only then"
# Allowlisted environment: nothing the caller exported (secrets, other TEST_RUNNER_*) reaches the
# build or the runner. xcodebuild forwards TEST_RUNNER_* to the runner without the prefix.
set +e
env -i \
  PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
  LANG=en_US.UTF-8 ${DEVELOPER_DIR:+"DEVELOPER_DIR=$DEVELOPER_DIR"} \
  TEST_RUNNER_UAT_BASE_URL="$BASE_URL" \
  TEST_RUNNER_UAT_CREDENTIALS_FILE="$snapshot" \
  TEST_RUNNER_UAT_OUT_DIR="$stage" \
  xcodebuild test \
    -project Vesta.xcodeproj -scheme VestaUAT \
    -destination "platform=iOS Simulator,id=$UDID" \
    -only-testing:VestaUATTests \
    -resultBundlePath "$result" \
    -skipPackagePluginValidation -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    >"$console" 2>&1
status=$?
set -e

# --- Fail-closed credential scan -------------------------------------------------------------

scan="$tmp/scan"
mkdir -p "$scan/raw"
scan_errors=()
xr() { xcrun xcresulttool "$@" --path "$result" 2>>"$scan/xcresulttool-errors.txt"; }

if [[ ! -d "$result" ]]; then
  scan_errors+=("no result bundle")
else
  if ! xr get content-availability >"$scan/availability.json"; then
    scan_errors+=("content-availability export failed")
  elif ! python3 -I - "$scan/availability.json" >"$scan/logs.txt" <<'PY'; then
import json, sys
info = json.load(open(sys.argv[1]))
if not info.get("hasTestResults") or not info.get("hasDiagnostics"):
    sys.exit(1)
for log in info.get("logs", []):
    print(log)
PY
    scan_errors+=("result bundle lacks test results or diagnostics")
  else
    while IFS= read -r type; do
      xr get log --type "$type" >"$scan/log-$type.json" || scan_errors+=("$type log export failed")
    done <"$scan/logs.txt"
  fi
  xr get test-results summary >"$scan/summary.json" || scan_errors+=("summary export failed")
  xr get test-results tests >"$scan/tests.json" || scan_errors+=("tests export failed")
  xr export attachments --output-path "$scan/attachments" >/dev/null || scan_errors+=("attachments export failed")
  xr export diagnostics --output-path "$scan/diagnostics" >/dev/null || scan_errors+=("diagnostics export failed")
  if python3 -I - "$scan/tests.json" >"$scan/test-ids.txt" <<'PY'; then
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
      xr get test-results activities --test-id "$test_id" >"$scan/activities-$n.json" || scan_errors+=("activities export failed")
      xr get test-results test-details --test-id "$test_id" >"$scan/details-$n.json" || scan_errors+=("test details export failed")
    done <"$scan/test-ids.txt"
  else
    scan_errors+=("no test case in the result bundle")
  fi
  # The object store is zstd-compressed: every zstd frame must decompress (others are scanned raw).
  while IFS= read -r -d '' f; do
    if [[ "$(head -c 4 "$f" | xxd -p)" == "28b52ffd" ]]; then
      zstd -q -d -c "$f" >"$scan/raw/$(basename "$f")" || scan_errors+=("zstd failed on $(basename "$f")")
    fi
  done < <(find "$result" -type f -print0)
fi
# Staged output must be plain files only.
if [[ -n "$(find "$stage" -mindepth 1 \( ! -type f -o -type l \) -print -quit)" ]]; then
  scan_errors+=("staged output holds something other than plain files")
fi

set +e
UAT_SCAN_CONTEXT="$SCAN_CONTEXT" python3 -I - "$snapshot" "$console" "$result" "$scan" "$stage" <<'PY'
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
    print("uat: credential snapshot is incomplete; cannot verify the run", file=sys.stderr)
    sys.exit(2)

needles = []
for key, value in values.items():
    for form in {value, json.dumps(value)[1:-1], html.escape(value), quote(value, safe="")}:
        for encoding in ("utf-8", "utf-16-le", "utf-16-be"):
            needles.append((key, form.encode(encoding)))
pad = max(len(n) for _, n in needles)

hits, errors, scanned = set(), [], 0
def scan(path):
    global scanned
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError as error:
        errors.append(f"{path}: {error.strerror}")
        return
    scanned += 1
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

def walk_error(error):
    errors.append(f"{error.filename}: {error.strerror}")

for root in roots:
    if os.path.isfile(root):
        scan(root)
    elif os.path.isdir(root):
        for dirpath, _, files in os.walk(root, onerror=walk_error):
            for name in files:
                scan(os.path.join(dirpath, name))
    else:
        errors.append(f"{root}: missing")

for message in errors:
    print(f"uat: scan could not read {message}", file=sys.stderr)
for path, key in sorted(hits):
    print(f"uat: CREDENTIAL LEAK ({key}) in {path}", file=sys.stderr)
sys.exit(1 if hits or errors or scanned == 0 else 0)
PY
scan_status=$?
set -e

if [[ "$scan_status" != 0 || ${#scan_errors[@]} -gt 0 ]]; then
  for reason in "${scan_errors[@]+"${scan_errors[@]}"}"; do echo "uat: scan incomplete: $reason" >&2; done
  echo "uat: FAILED the credential scan; nothing was published, and the log, bundle and staged" >&2
  echo "uat: output are deleted unseen" >&2
  exit 3
fi
echo "uat: credential scan clean (console log, result bundle, staged output)"

grep -E '^UAT: |error:|\*\* TEST|Test Case .*(passed|failed)|Executed [0-9]+ test' "$console" || true
if [[ "$status" != 0 ]]; then
  echo "uat: xcodebuild failed ($status); last lines:"
  tail -n 60 "$console"
fi

# Publish only verified output.
reject_symlinks "$OUT" UAT_OUT_DIR
mkdir -p "$OUT"
reject_symlinks "$OUT" UAT_OUT_DIR
find "$stage" -mindepth 1 -maxdepth 1 -type f -exec mv -n {} "$OUT/" \;

if [[ -n "$KEEP_BUNDLE" && -d "$result" ]]; then
  mv "$result" "$KEEP_BUNDLE"
  echo "uat: kept the result bundle at $KEEP_BUNDLE (treat it as sensitive)"
fi

captured="$(find "$OUT" -maxdepth 1 -type f -name '[0-9][0-9]-*-ios.png' | wc -l | tr -d ' ')"
skipped=0
if [[ -s "$OUT/skipped-ios.txt" ]]; then skipped="$(wc -l <"$OUT/skipped-ios.txt" | tr -d ' ')"; fi
echo "uat: captured $captured, skipped $skipped (published to $OUT)"
if [[ -s "$OUT/skipped-ios.txt" ]]; then cat "$OUT/skipped-ios.txt"; fi
exit "$status"
