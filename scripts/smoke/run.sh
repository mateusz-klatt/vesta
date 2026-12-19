#!/usr/bin/env bash
# Taps through a Release build on the newest iOS 27 simulator, against scripts/smoke/server.py.
# Made for a throwaway CI machine: it adds a test CA to the simulator and leaves it there.
# Usage: scripts/smoke/run.sh OUTPUT_DIR   (after `make setup`, with an Xcode 27 selected)
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "${CI:-}" != "true" && "${SMOKE_ALLOW_LOCAL:-0}" != "1" ]]; then
    echo "refusing: scripts/smoke/run.sh installs a test CA into an iOS 27 simulator; set SMOKE_ALLOW_LOCAL=1 to run locally" >&2
    exit 2
fi
out="${1:?output directory}"
mkdir -p "$out"
work="$(mktemp -d)"
port=8444
server_pid=""
booted_sim=""
cleanup() {
    [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null || true
    [ -z "$booted_sim" ] || xcrun simctl shutdown "$booted_sim" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

sim="$(xcrun simctl list devices available -j | python3 -I -c '
import json, re, sys
found = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    version = re.search(r"iOS-(27(?:-\d+)*)$", runtime)
    phones = [d["udid"] for d in devices if re.fullmatch(r"iPhone \d+ Pro", d["name"]) and d.get("state") == "Shutdown"]
    if not phones:
        phones = [d["udid"] for d in devices if d["name"].startswith("iPhone") and d.get("state") == "Shutdown"]
    if not phones:
        phones = [d["udid"] for d in devices if re.fullmatch(r"iPhone \d+ Pro", d["name"])]
    if version and phones:
        found.append(([int(part) for part in version[1].split("-")], phones[0]))
print(max(found)[1] if found else "")')"
[ -n "$sim" ] || { echo "No iPhone simulator with iOS 27 here" >&2; exit 1; }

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
boot_err=""
if boot_err="$(xcrun simctl boot "$sim" 2>&1)"; then
    booted_sim="$sim"
elif [[ "$boot_err" != *"Unable to boot device in current state: Booted"* ]]; then
    echo "$boot_err" >&2
    exit 1
fi
xcrun simctl bootstatus "$sim" > /dev/null
xcrun simctl keychain "$sim" add-root-cert "$work/ca.crt"
curl --noproxy '*' --silent --fail --max-time 5 --retry 20 --retry-connrefused --retry-delay 1 --cacert "$work/ca.crt" \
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
