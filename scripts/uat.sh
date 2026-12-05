#!/bin/bash
# Opt-in UAT flow (VestaUATTests) against a LOCAL dev hestia. See docs/UAT.md.
#
#   UAT_DEVICE_UDID       simulator UDID to run on (required; a concrete UDID, never a name).
#                         The run owns it: Vesta is uninstalled and its keychain is reset first.
#   UAT_CREDENTIALS_FILE  HESTIA_USER=… / HESTIA_PASSWORD=… lines (required): a regular file you
#                         own with mode 0600. Only its PATH is passed on; the Debug-only app seam
#                         reads it and signs in, so no value passes through an XCTest action or field.
#   UAT_OUT_DIR           host directory for NN-<screen>-ios.png + skipped-ios.txt (required;
#                         must not already hold iOS output, so old shots can't pass as new ones)
#   UAT_BASE_URL          default https://localhost:8443. https to localhost or a loopback/private
#                         IP literal; plain http only to a loopback IP literal.
#   UAT_CA_CERT           optional local CA (e.g. the dev stack's ca.crt), added to the
#                         simulator keychain so real ATS validates the local TLS terminator
#   UAT_SCAN_CONTEXT      1: print the masked surroundings of a credential-scan hit (debugging)
#   UAT_RESULT_BUNDLE     optional NEW path (must not exist) to keep the .xcresult. By default
#                         the bundle stays in a run-owned temp dir that is deleted on exit.
#
# Fails closed: after the run the console log, the result bundle (raw and exported through
# xcresulttool) and everything in UAT_OUT_DIR are scanned for the credential values. Any hit
# fails the run and the hit is never printed.
set -euo pipefail
umask 077

cd "$(dirname "$0")/.."

die() { echo "uat: $*" >&2; exit 1; }

UDID="${UAT_DEVICE_UDID:-}"
CREDS="${UAT_CREDENTIALS_FILE:-}"
OUT="${UAT_OUT_DIR:-}"
BASE_URL="${UAT_BASE_URL:-https://localhost:8443}"
CA_CERT="${UAT_CA_CERT:-}"
KEEP_BUNDLE="${UAT_RESULT_BUNDLE:-}"
BUNDLE_ID="ie.klatt.vesta"

# --- Inputs -------------------------------------------------------------------------------

[[ "$UDID" =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] \
  || die "set UAT_DEVICE_UDID to a concrete simulator UDID (see 'xcrun simctl list devices')"
[[ -z "${UAT_RESET:-}" || "${UAT_RESET}" == 1 ]] \
  || die "UAT_RESET=0 is not supported: every run starts from a reset simulator (docs/UAT.md)"

[[ -n "$CREDS" ]] || die "set UAT_CREDENTIALS_FILE"
[[ -f "$CREDS" && ! -L "$CREDS" ]] || die "UAT_CREDENTIALS_FILE must be a regular file (not a symlink)"
[[ "$(stat -f %u "$CREDS")" == "$(id -u)" ]] || die "UAT_CREDENTIALS_FILE must be owned by you"
[[ "$(stat -f %Lp "$CREDS")" == 600 ]] || die "UAT_CREDENTIALS_FILE must have mode 0600"
[[ -r "$CREDS" ]] || die "UAT_CREDENTIALS_FILE is not readable"

[[ -n "$OUT" ]] || die "set UAT_OUT_DIR"
[[ -z "$CA_CERT" || ( -f "$CA_CERT" && -r "$CA_CERT" ) ]] || die "UAT_CA_CERT is not a readable file"
[[ -d Vesta.xcodeproj ]] || die "Vesta.xcodeproj missing; run 'make setup' (or use 'make uat')"

if [[ -n "$KEEP_BUNDLE" ]]; then
  [[ "$KEEP_BUNDLE" == *.xcresult ]] || die "UAT_RESULT_BUNDLE must end in .xcresult"
  [[ ! -e "$KEEP_BUNDLE" && ! -L "$KEEP_BUNDLE" ]] || die "UAT_RESULT_BUNDLE already exists; give a new path"
  [[ -d "$(dirname "$KEEP_BUNDLE")" ]] || die "UAT_RESULT_BUNDLE's parent directory does not exist"
fi

# Credentials only ever go to this machine or the private LAN. Parsed structurally: the host
# must be exactly `localhost` or an IP literal in a loopback/private range (no DNS names).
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
if parts.scheme not in ("https", "http"):
    reject("UAT_BASE_URL must be https (or http to a loopback IP literal)")
if "@" in parts.netloc or parts.username is not None or parts.password is not None:
    reject("UAT_BASE_URL must not carry user info")
if url != f"{parts.scheme}://{parts.netloc}":
    reject("UAT_BASE_URL must be an origin (no path, query or fragment)")
try:
    parts.port
except ValueError:
    reject("UAT_BASE_URL has an invalid port")
host = parts.hostname or ""
if host == "localhost":
    loopback_literal = False
else:
    if "%" in host:
        reject("UAT_BASE_URL must not use an IPv6 zone")
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        reject(f"UAT_BASE_URL host must be localhost or an IP literal (got '{host}')")
    private = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7")]
    loopback_literal = ip.is_loopback
    if not loopback_literal and not any(ip in net for net in private):
        reject(f"UAT_BASE_URL host must be loopback or private (got '{host}')")
if parts.scheme == "http" and not loopback_literal:
    reject("plain http is allowed only to a loopback IP literal (127.0.0.0/8 or ::1)")
PY

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
CREDS="$(cd "$(dirname "$CREDS")" && pwd)/$(basename "$CREDS")"
if compgen -G "$OUT/*-ios.png" >/dev/null || [[ -e "$OUT/skipped-ios.txt" ]]; then
  die "UAT_OUT_DIR already holds iOS output; use an empty directory"
fi

# --- Run-owned state: lock, temp dir, simulator ---------------------------------------------

lock_root="/tmp/vesta-uat-$(id -u)"
mkdir -p "$lock_root"
[[ -O "$lock_root" && ! -L "$lock_root" ]] || die "$lock_root is not a directory owned by you"
lock="$lock_root/$UDID.lock"
lock_owned=0
tmp=""
booted_here=0

cleanup() {
  if [[ "$booted_here" == 1 ]]; then xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true; fi
  # Only the temp dir this run created; never a caller-supplied path.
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

state="$(xcrun simctl list devices -j | python3 -I -c '
import json, sys
udid = sys.argv[1].upper()
for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["udid"].upper() == udid:
            print(d["state"]); sys.exit(0)
print("missing")' "$UDID")"
case "$state" in
  Shutdown)
    # Shutdown ownership is claimed only after this run's own boot succeeds.
    xcrun simctl boot "$UDID" || die "could not boot $UDID"
    booted_here=1 ;;
  Booted) echo "uat: $UDID is already booted; it is left running afterwards" ;;
  missing) die "no simulator with UDID $UDID" ;;
  *) die "simulator $UDID is '$state'; retry when it is Shutdown or Booted" ;;
esac
xcrun simctl bootstatus "$UDID" -b >/dev/null

# The run owns its session and pairing: always start without Vesta and with an empty
# keychain, so no earlier session (or receipt pairing) can be restored and later revoked.
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl keychain "$UDID" reset
if [[ -n "$CA_CERT" ]]; then
  xcrun simctl keychain "$UDID" add-root-cert "$CA_CERT"
fi

# One xcodebuild at a time on this shared host.
while pgrep -x xcodebuild >/dev/null; do
  echo "uat: waiting for another xcodebuild to finish…"
  sleep 15
done

result="$tmp/uat.xcresult"
console="$tmp/console.log"

echo "uat: running VestaUATTests on $UDID against $BASE_URL; screenshots -> $OUT"
echo "uat: xcodebuild output is shown after the credential scan"
# xcodebuild forwards TEST_RUNNER_-prefixed variables to the test runner without the prefix.
set +e
TEST_RUNNER_UAT_BASE_URL="$BASE_URL" \
TEST_RUNNER_UAT_CREDENTIALS_FILE="$CREDS" \
TEST_RUNNER_UAT_OUT_DIR="$OUT" \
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
mkdir -p "$scan"
export_failed=0
if [[ -d "$result" ]]; then
  xr() { xcrun xcresulttool "$@" --path "$result" 2>>"$scan/xcresulttool-errors.txt"; }
  xr get test-results summary >"$scan/summary.json" || export_failed=1
  xr get test-results tests >"$scan/tests.json" || export_failed=1
  for type in action console build; do
    xr get log --type "$type" >"$scan/log-$type.json" || true   # absent log types are not an error
  done
  xr export attachments --output-path "$scan/attachments" || export_failed=1
  xr export diagnostics --output-path "$scan/diagnostics" || export_failed=1
  while IFS= read -r test_id; do
    [[ -n "$test_id" ]] || continue
    safe="${test_id//[^A-Za-z0-9]/_}"
    xr get test-results activities --test-id "$test_id" >"$scan/activities-$safe.json" || export_failed=1
    xr get test-results test-details --test-id "$test_id" >"$scan/details-$safe.json" || export_failed=1
  done < <(python3 -I -c '
import json, sys
def walk(nodes):
    for n in nodes:
        if n.get("nodeType") == "Test Case" and n.get("nodeIdentifier"):
            print(n["nodeIdentifier"])
        walk(n.get("children", []))
try:
    walk(json.load(open(sys.argv[1])).get("testNodes", []))
except Exception:
    sys.exit(1)' "$scan/tests.json" || echo "")
  # The bundle's object store is zstd-compressed; scan it decompressed as well as raw.
  if command -v zstd >/dev/null; then
    mkdir -p "$scan/raw"
    find "$result" -type f -name 'data.*' -print0 | while IFS= read -r -d '' f; do
      zstd -q -d -c "$f" >"$scan/raw/$(basename "$f")" 2>/dev/null || rm -f "$scan/raw/$(basename "$f")"
    done
  fi
fi

set +e
python3 -I - "$CREDS" "$console" "$result" "$scan" "$OUT" <<'PY'
import html, json, os, sys
from urllib.parse import quote

creds_path, *roots = sys.argv[1:]
values = {}
with open(creds_path, encoding="utf-8") as fh:
    for line in fh.read().splitlines():
        key, sep, value = line.partition("=")
        if sep and key.strip() in ("HESTIA_USER", "HESTIA_PASSWORD") and value.strip():
            values[key.strip()] = value.strip()
if len(values) != 2:
    print("uat: credentials file is incomplete; cannot verify the run", file=sys.stderr)
    sys.exit(2)

needles = []
for key, value in values.items():
    forms = {value, json.dumps(value)[1:-1], html.escape(value), quote(value, safe="")}
    for form in forms:
        for encoding in ("utf-8", "utf-16-le", "utf-16-be"):
            needles.append((key, form.encode(encoding)))

hits = set()
def scan(path):
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        print(f"uat: could not read {path} for the credential scan", file=sys.stderr)
        hits.add((path, "unreadable"))
        return
    for key, needle in needles:
        at = data.find(needle)
        if at < 0:
            continue
        hits.add((path, key))
        if os.environ.get("UAT_SCAN_CONTEXT") == "1":
            # Masked surroundings of the first hit, to find what wrote it; values never print.
            # The window is widened by the longest needle, masked, then trimmed by the same
            # amount, so no value cut at a window edge can survive partially.
            pad = max(len(n) for _, n in needles)
            window = data[max(0, at - 120 - pad):at + len(needle) + 120 + pad]
            for _, other in sorted(needles, key=lambda kn: -len(kn[1])):
                window = window.replace(other, b"<masked>")
            window = window[pad:len(window) - pad] if len(window) > 2 * pad else b""
            text = window.decode("utf-8", "replace").encode("unicode_escape").decode("ascii")
            print(f"uat:   context: {text}", file=sys.stderr)

for root in roots:
    if os.path.isfile(root):
        scan(root)
    elif os.path.isdir(root):
        for dirpath, _, files in os.walk(root):
            for name in files:
                scan(os.path.join(dirpath, name))

out_root = os.path.realpath(roots[-1]) + os.sep
for path, key in sorted(hits):
    print(f"uat: CREDENTIAL LEAK ({key}) in {path}", file=sys.stderr)
    # A leaking file in the output dir is removed (only files this scan found there).
    if os.path.realpath(path).startswith(out_root) and os.path.isfile(path):
        os.remove(path)
        print(f"uat: removed {path}", file=sys.stderr)
sys.exit(1 if hits else 0)
PY
scan_status=$?
set -e

if [[ "$scan_status" != 0 || "$export_failed" != 0 ]]; then
  [[ "$export_failed" == 0 ]] || echo "uat: could not export the result bundle for the credential scan" >&2
  # The temp dir (console log, result bundle, exports) is deleted on exit.
  echo "uat: FAILED the credential scan; the console log and result bundle were deleted unseen" >&2
  exit 3
fi
echo "uat: credential scan clean (console log, result bundle, $OUT)"

grep -E '^UAT: |error:|\*\* TEST|Test Case .*(passed|failed)|Executed [0-9]+ test' "$console" || true
if [[ "$status" != 0 ]]; then
  echo "uat: xcodebuild failed ($status); last lines:"
  tail -n 60 "$console"
fi

if [[ -n "$KEEP_BUNDLE" && -d "$result" ]]; then
  mv "$result" "$KEEP_BUNDLE"
  echo "uat: kept the result bundle at $KEEP_BUNDLE (treat it as sensitive)"
fi

captured="$(find "$OUT" -maxdepth 1 -type f -name '[0-9][0-9]-*-ios.png' | wc -l | tr -d ' ')"
skipped=0
if [[ -s "$OUT/skipped-ios.txt" ]]; then skipped="$(wc -l <"$OUT/skipped-ios.txt" | tr -d ' ')"; fi
echo "uat: captured $captured, skipped $skipped (see $OUT/skipped-ios.txt)"
if [[ -s "$OUT/skipped-ios.txt" ]]; then cat "$OUT/skipped-ios.txt"; fi
exit "$status"
