#!/usr/bin/env bash
# Taps through a Release build on a disposable iOS 27 simulator, against scripts/smoke/server.py.
# Creates a dedicated simulator, installs a temporary test CA into it, and shuts down + deletes it on exit.
# Usage: scripts/smoke/run.sh OUTPUT_DIR   (after `make setup`, with an Xcode 27 selected)
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "${CI:-}" != "true" && "${SMOKE_ALLOW_LOCAL:-0}" != "1" ]]; then
    echo "refusing: scripts/smoke/run.sh creates a temporary iOS 27 simulator with a test CA; set SMOKE_ALLOW_LOCAL=1 to run locally" >&2
    exit 2
fi
out="${1:?output directory}"
mkdir -p "$out"
work="$(mktemp -d)"
port=8444
server_pid=""
created_sim=""
cleanup() {
    local rc=$?
    [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null || true
    if [ -n "$created_sim" ]; then
        xcrun simctl shutdown "$created_sim" 2>/dev/null || true
        if ! xcrun simctl delete "$created_sim"; then
            echo "error: failed to delete disposable smoke simulator $created_sim (may still hold the test CA)" >&2
            [ "$rc" -ne 0 ] || rc=1
        fi
    fi
    rm -rf "$work"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

pair="$(xcrun simctl list runtimes available -j | python3 -I -c '
import json, re, sys
candidates = []
for rt in json.load(sys.stdin).get("runtimes", []):
    if rt.get("platform") != "iOS" or not rt.get("isAvailable"):
        continue
    ver_parts = [int(p) for p in re.findall(r"\d+", rt.get("version", ""))]
    if not ver_parts or ver_parts[0] != 27:
        continue
    phones = [t for t in rt.get("supportedDeviceTypes", [])
              if t.get("productFamily") == "iPhone" or t.get("name", "").startswith("iPhone")]
    pros = [t for t in phones if re.fullmatch(r"iPhone \d+ Pro", t.get("name", ""))]
    chosen = (pros or phones)[-1] if (pros or phones) else None
    if chosen and rt.get("identifier") and chosen.get("identifier"):
        candidates.append((ver_parts, bool(pros), rt["identifier"], chosen["identifier"]))
if candidates:
    best = max(candidates)
    print(f"{best[2]}\t{best[3]}")')"
[ -n "$pair" ] || { echo "No compatible iOS 27 iPhone simulator runtime/device type available here" >&2; exit 1; }
runtime="${pair%%$'\t'*}"
device_type="${pair#*$'\t'}"

sim="$(xcrun simctl create "Vesta-Smoke-$$" "$device_type" "$runtime")"
created_sim="$sim"

(
    cd "$work"
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout ca.key -out ca.crt -subj "/CN=Vesta smoke test CA" \
        -addext "basicConstraints=critical,CA:TRUE"
    openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj "/CN=127.0.0.1"
    printf 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' > leaf.ext
    openssl x509 -req -in leaf.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 30 -extfile leaf.ext -out leaf.crt
) 2> "$out/openssl.log"

python3 -I scripts/smoke/server.py "$work/leaf.crt" "$work/leaf.key" "$port" > "$out/requests.log" 2>&1 &
server_pid=$!
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b > /dev/null
xcrun simctl keychain "$sim" add-root-cert "$work/ca.crt"
curl -q --noproxy '*' --silent --fail --max-time 5 --retry 20 --retry-connrefused --retry-delay 1 --cacert "$work/ca.crt" \
    --output /dev/null "https://127.0.0.1:$port/api/auth/features"

status=0
TEST_RUNNER_SMOKE_URL="https://127.0.0.1:$port" xcodebuild test \
    -project Vesta.xcodeproj -scheme VestaSmoke -destination "id=$sim" \
    -skipPackagePluginValidation -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    -resultBundlePath "$out/smoke.xcresult" > "$out/xcodebuild.log" 2>&1 || status=$?
grep -E "SMOKE|error:|Terminating app|Test Case .*(passed|failed)|\*\* TEST" "$out/xcodebuild.log" | cut -c1-400 || true
echo "Requests:"
sort "$out/requests.log" | uniq -c
exit "$status"
