#!/bin/bash
# Alarm UAT wrapper: runs the LOCAL devstack from HESTIA_REPO with a clean environment
# (no inherited HESTIA_*/push-provider variables), so nothing but loopback is ever contacted.
#   uatctl.sh stack <devstack.sh args>   | uatctl.sh seed <alarm_uat.py args> | uatctl.sh proxy
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DEV="${DEVSTACK_HOME:-$HOME/uat/vesta-dev}"; REPO="${HESTIA_REPO:-$HOME/projects/hestia}"; D="$DEV/data"
clean=(env -i "HOME=$HOME" "PATH=$PATH" "USER=${USER:-$(id -un)}" "LANG=en_US.UTF-8" "HESTIA_REPO=$REPO" "DEVSTACK_HOME=$DEV" "UAT_QR=${UAT_QR:-}"
       "UAT_TLS_FORWARDED=${UAT_TLS_FORWARDED:-}" "UAT_TLS_PORT=${UAT_TLS_PORT:-8443}" "HESTIA_WEB_PORT=${HESTIA_WEB_PORT:-8927}"
       "HESTIA_LISTEN_PORT=${HESTIA_LISTEN_PORT:-8925}" "HESTIA_CONTROL_PORT=${HESTIA_CONTROL_PORT:-8926}")
if [[ -n "${PYTHON314_BIN:-}" ]]; then clean+=("PYTHON314_BIN=$PYTHON314_BIN"); fi
hestia=("${clean[@]}" "PYTHONPATH=$REPO" PYTHONDONTWRITEBYTECODE=1 HESTIA_PERSIST=sqlite
        "HESTIA_DB=$D/hestia.db" "HESTIA_AUTH_USERS_FILE=$D/users.json")
cmd="${1:-}"; shift || true
case "$cmd" in
  stack)
    if [[ "${1:-}" == "tunnel-up" ]]; then
      echo "refusing: tunnel-up exposes the devstack publicly; uatctl.sh is loopback-only" >&2
      exit 2
    fi
    exec "${clean[@]}" "$HERE/../devstack/devstack.sh" "$@"
    ;;
  seed)  cd "$DEV"; exec "${hestia[@]}" "$DEV/.venv/bin/python" -B "$HERE/alarm_uat.py" "$@" ;;
  proxy) exec "${clean[@]}" "$DEV/.venv/bin/python" -B "$HERE/fault_proxy.py" ;;
  *) echo "usage: uatctl.sh stack|seed|proxy ..." >&2; exit 2 ;;
esac
