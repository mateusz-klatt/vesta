#!/bin/bash
# Signs the Android app in as devowner from its sign-in screen. The password reaches the emulator through stdin
# only, and the UI is never dumped while it is on screen. Pass "server" to enter the server address first.
set -euo pipefail
set +x  # never trace credentials or sq() arguments when invoked under bash -x
d() { python3 "$(dirname "$0")/droid.py" "$@"; }
DEV="${DEVSTACK_HOME:-$HOME/uat/vesta-dev}"
DATA="$DEV/data"
CREDS="$DATA/credentials"
[[ -f "$DATA/.vesta-devstack" ]] || { echo "refusing: $DATA is not a devstack directory" >&2; exit 1; }
[[ -f "$CREDS" && ! -L "$CREDS" ]] || { echo "refusing: missing regular credentials file $CREDS" >&2; exit 1; }
mode="$(stat -c '%a' "$CREDS" 2>/dev/null || stat -f '%Lp' "$CREDS")"
[[ "$mode" == "600" ]] || { echo "refusing: $CREDS must be mode 600 (got $mode)" >&2; exit 1; }
[[ "$(id -u)" == "$(stat -c '%u' "$CREDS" 2>/dev/null || stat -f '%u' "$CREDS")" ]] || {
    echo "refusing: $CREDS is not owned by the current user" >&2; exit 1
}

HESTIA_USER=""
HESTIA_PASSWORD=""
while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" == *=* ]] || continue
    k="${line%%=*}"
    v="${line#*=}"
    case "$k" in
        HESTIA_USER) HESTIA_USER="$v" ;;
        HESTIA_PASSWORD) HESTIA_PASSWORD="$v" ;;
    esac
done < "$CREDS"
[[ -n "$HESTIA_USER" && -n "$HESTIA_PASSWORD" ]] || { echo "error: credentials missing HESTIA_USER or HESTIA_PASSWORD" >&2; exit 1; }

sq() {
    local q="'\"'\"'"
    printf "'%s'" "${1//\'/$q}"
}

if [ "${1:-}" = server ]; then
    d "tap:Server address"
    printf "input text %s\n" "$(sq "http://127.0.0.1:${HESTIA_WEB_PORT:-8927}")" | ea shell
    d tap:Connect wait:5
fi
d tap:Username; printf "input text %s\n" "$(sq "$HESTIA_USER")" | ea shell
d tap:Password; printf "input text %s\n" "$(sq "$HESTIA_PASSWORD")" | ea shell
ea shell input tap 540 1040; sleep 8   # Sign in
