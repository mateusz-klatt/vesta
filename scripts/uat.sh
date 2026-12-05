#!/bin/bash
# Opt-in UAT flow (VestaUATTests) against a LOCAL dev hestia. See docs/UAT.md.
#
#   UAT_DEVICE_UDID       simulator to run on (required; never share one with another run)
#   UAT_CREDENTIALS_FILE  file with HESTIA_USER=… / HESTIA_PASSWORD=… lines (required).
#                         Only its PATH is passed on; the test reads it inside the runner.
#   UAT_OUT_DIR           host directory for NN-<screen>-ios.png + skipped-ios.txt (required)
#   UAT_BASE_URL          default https://localhost:8443 (loopback or private-LAN only)
#   UAT_CA_CERT           optional local CA (e.g. the dev stack's ca.crt), added to the
#                         simulator keychain so real ATS validates the local TLS terminator
#   UAT_RESET             1 (default): uninstall Vesta and reset the simulator keychain first,
#                         so step 01 is a genuinely fresh launch. 0 keeps existing state.
#   UAT_RESULT_BUNDLE     optional path to keep the .xcresult. By default it is written to a
#                         temp dir and deleted, because UI-test activity logs record typed text.
set -euo pipefail

cd "$(dirname "$0")/.."

die() { echo "uat: $*" >&2; exit 1; }

UDID="${UAT_DEVICE_UDID:-}"
CREDS="${UAT_CREDENTIALS_FILE:-}"
OUT="${UAT_OUT_DIR:-}"
BASE_URL="${UAT_BASE_URL:-https://localhost:8443}"
CA_CERT="${UAT_CA_CERT:-}"
RESET="${UAT_RESET:-1}"
BUNDLE_ID="ie.klatt.vesta"

[[ -n "$UDID" ]] || die "set UAT_DEVICE_UDID to a simulator UDID"
[[ -n "$CREDS" ]] || die "set UAT_CREDENTIALS_FILE"
[[ -r "$CREDS" ]] || die "credentials file is not readable"
[[ -n "$OUT" ]] || die "set UAT_OUT_DIR"
[[ -z "$CA_CERT" || -r "$CA_CERT" ]] || die "UAT_CA_CERT is not readable"
[[ -d Vesta.xcodeproj ]] || die "Vesta.xcodeproj missing; run 'make setup' (or use 'make uat')"

# Credentials only ever go to loopback, or to a private-LAN host behind local-CA HTTPS.
# Never a public host or tunnel.
scheme="${BASE_URL%%://*}"
hostport="${BASE_URL#*://}"
hostport="${hostport%%/*}"
case "$hostport" in
  \[*\]*) host="${hostport#\[}"; host="${host%%\]*}" ;;
  *) host="${hostport%%:*}" ;;
esac
case "$host" in
  localhost|127.*|::1) ;;
  10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|*.local)
    [[ "$scheme" == "https" ]] || die "non-loopback hosts must use local-CA https" ;;
  *) die "UAT_BASE_URL must be loopback or a private-LAN host (got host '$host')" ;;
esac
[[ "$scheme" == "https" || "$scheme" == "http" ]] || die "UAT_BASE_URL must be http(s)"

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
CREDS="$(cd "$(dirname "$CREDS")" && pwd)/$(basename "$CREDS")"

# One xcodebuild at a time on this shared host.
while pgrep -x xcodebuild >/dev/null; do
  echo "uat: waiting for another xcodebuild to finish…"
  sleep 15
done

booted_here=0
if ! xcrun simctl list devices | grep -q "$UDID) (Booted)"; then
  booted_here=1
fi
xcrun simctl bootstatus "$UDID" -b >/dev/null

tmp="$(mktemp -d)"
cleanup() {
  rm -rf "$tmp"
  if [[ "$booted_here" == 1 ]]; then xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

if [[ "$RESET" == 1 ]]; then
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  # Keychain items survive an uninstall; reset so no earlier session is restored.
  xcrun simctl keychain "$UDID" reset
fi
if [[ -n "$CA_CERT" ]]; then
  xcrun simctl keychain "$UDID" add-root-cert "$CA_CERT"
fi

result="${UAT_RESULT_BUNDLE:-$tmp/uat.xcresult}"
rm -rf "$result"

echo "uat: running VestaUATTests on $UDID against $BASE_URL; screenshots -> $OUT"
# xcodebuild forwards TEST_RUNNER_-prefixed variables to the test runner without the prefix.
# The sed is defence in depth: it masks any quoted text in UI "Type …" activity lines.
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
  2>&1 | sed -E "s/(Typ(e|ing) )(\"[^\"]*\"|'[^']*'|“[^”]*”)/\1<redacted>/g"
status="${PIPESTATUS[0]}"
set -e

echo "uat: screenshots:"
ls -1 "$OUT"/*-ios.png 2>/dev/null || echo "  (none)"
if [[ -s "$OUT/skipped-ios.txt" ]]; then
  echo "uat: skipped (see $OUT/skipped-ios.txt):"
  cat "$OUT/skipped-ios.txt"
fi
exit "$status"
