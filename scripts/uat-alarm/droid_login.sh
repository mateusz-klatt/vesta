#!/bin/bash
# Signs the Android app in as devowner from its sign-in screen. The password reaches the emulator through stdin
# only, and the UI is never dumped while it is on screen. Pass "server" to enter the server address first.
set -euo pipefail
d() { python3 "$(dirname "$0")/droid.py" "$@"; }
if [ "${1:-}" = server ]; then d "tap:Server address"; echo "input text http://127.0.0.1:8927" | ea shell; d tap:Connect wait:5; fi
set -a; . "${DEVSTACK_HOME:-$HOME/uat/vesta-dev}/data/credentials"; set +a
d tap:Username; echo "input text $HESTIA_USER" | ea shell
d tap:Password; printf "input text '%s'\n" "$HESTIA_PASSWORD" | ea shell
ea shell input tap 540 1040; sleep 8   # Sign in
