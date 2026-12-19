#!/usr/bin/env bash
set -euo pipefail

# The scripts are in the repository. The venv, database, generated secrets and logs never are.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEVSTACK_DIR="${DEVSTACK_HOME:-$HOME/uat/vesta-dev}"
if [[ "$DEVSTACK_DIR" != /* ]]; then
    echo "error: DEVSTACK_HOME must be an absolute path" >&2
    exit 2
fi
HESTIA_REPO="${HESTIA_REPO:-$HOME/projects/hestia}"
VENV_DIR="$DEVSTACK_DIR/.venv"
VENV_PYTHON="$VENV_DIR/bin/python"
DATA_DIR="$DEVSTACK_DIR/data"
SECRETS_DIR="$DATA_DIR/secrets"
CONSENT_DIR="$DATA_DIR/budget-consent"
PID_FILE="$DATA_DIR/hestia.pid"
LOG_FILE="$DATA_DIR/hestia.log"
CRED_FILE="$DATA_DIR/credentials"
SESSION_SECRET_FILE="$SECRETS_DIR/session.secret"
RULE_KEY_FILE="$SECRETS_DIR/budget-rule.key"
MONTH_CFG_FILE="$DATA_DIR/month-budget-config.json"
RUNNING_CFG_HASH_FILE="$DATA_DIR/.running-month-config.sha256"
MARKER_FILE="$DATA_DIR/.vesta-devstack"
TLS_DIR="$DATA_DIR/tls"
TLS_PORT="${UAT_TLS_PORT:-8443}"
TLS_PID_FILE="$DATA_DIR/tls.pid"
TLS_LOG_FILE="$DATA_DIR/tls.log"
TUNNEL_PID_FILE="$DATA_DIR/tunnel.pid"
TUNNEL_LOG_FILE="$DATA_DIR/tunnel.log"
TUNNEL_URL_FILE="$DATA_DIR/tunnel.url"

WEB_HOST="127.0.0.1"
WEB_PORT="${HESTIA_WEB_PORT:-8927}"
LISTEN_HOST="127.0.0.1"
LISTEN_PORT="${HESTIA_LISTEN_PORT:-8925}"
CONTROL_HOST="127.0.0.1"
CONTROL_PORT="${HESTIA_CONTROL_PORT:-8926}"

usage() {
    cat <<'EOF'
Usage: devstack.sh <up|down|status|seed|local-up|tls-up|tls-down|tunnel-up|tunnel-down>

Commands:
  up          local-up + seed + tls-up; loopback only
  down        Stop the tunnel (if any), the TLS terminator and the local hestia server
  local-up    Ensure Python 3.14 venv + secrets exist and start local hestia on 127.0.0.1 (no tunnel)
  tunnel-up   PUBLIC, needs the owner's explicit yes each time: start a cloudflared quick tunnel to 127.0.0.1 and print its https URL
  tunnel-down Stop the cloudflared quick tunnel
  tls-up      Local CA + TLS terminator on https://127.0.0.1:8443 (UAT_TLS_PORT; CA cert: data/tls/ca.crt)
  tls-down    Stop the TLS terminator
  status  Report process and HTTP health status
  seed    Idempotently create test budget-owner user + synthetic budget data
EOF
}

find_python314() {
    local candidate
    for candidate in "${PYTHON314_BIN:-}" "$(command -v python3.14 2>/dev/null || true)" /usr/local/bin/python3.14 /opt/homebrew/bin/python3.14; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            if "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 14) else 1)' 2>/dev/null; then
                printf '%s\n' "$candidate"
                return 0
            fi
        fi
    done
    echo "error: Python 3.14 interpreter not found (install python@3.14 or set PYTHON314_BIN)" >&2
    return 1
}

# The data scripts rewrite the database, so they accept only one that this script created (MARKER_FILE).
ensure_devstack_home() {
    local parent="$DEVSTACK_DIR"
    while [[ ! -d "$parent" ]]; do parent="$(dirname "$parent")"; done
    if git -C "$parent" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        echo "error: $DEVSTACK_DIR is inside a git checkout; set DEVSTACK_HOME to a directory outside it" >&2
        return 1
    fi
    if [[ ! -e "$MARKER_FILE" ]]; then
        if [[ -e "$DATA_DIR/hestia.db" ]]; then
            echo "error: $DATA_DIR/hestia.db was not created by this devstack (no $MARKER_FILE)." >&2
            echo "Move it away, or create that empty file if you are sure the database is synthetic." >&2
            return 1
        fi
        mkdir -p "$DATA_DIR"
        : > "$MARKER_FILE"
    fi
}

ensure_dirs_and_secrets() {
    mkdir -p "$DATA_DIR" "$SECRETS_DIR" "$CONSENT_DIR"
    chmod 700 "$DATA_DIR" "$SECRETS_DIR"

    if [[ ! -s "$SESSION_SECRET_FILE" ]]; then
        umask 077
        "$VENV_PYTHON" -B -c 'import os, secrets, sys; p = sys.argv[1]; tmp = p + ".tmp"; fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600); os.write(fd, secrets.token_hex(32).encode("ascii")); os.close(fd); os.replace(tmp, p)' "$SESSION_SECRET_FILE"
    fi
    chmod 600 "$SESSION_SECRET_FILE"

    local key_size=0
    if [[ -f "$RULE_KEY_FILE" ]]; then
        key_size="$(wc -c < "$RULE_KEY_FILE" | tr -d '[:space:]')"
    fi
    if [[ "$key_size" != "32" ]]; then
        umask 077
        "$VENV_PYTHON" -B -c 'import os, sys; p = sys.argv[1]; tmp = p + ".tmp"; fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600); os.write(fd, os.urandom(32)); os.close(fd); os.replace(tmp, p)' "$RULE_KEY_FILE"
    fi
    chmod 600 "$RULE_KEY_FILE"
}

ensure_venv() {
    ensure_devstack_home
    if [[ ! -d "$HESTIA_REPO/hestia" || ! -f "$HESTIA_REPO/requirements.txt" ]]; then
        echo "error: hestia checkout not found at $HESTIA_REPO" >&2
        return 1
    fi
    if [[ ! -x "$VENV_PYTHON" ]]; then
        local py314
        py314="$(find_python314)"
        echo "Creating Python 3.14 venv at $VENV_DIR..."
        "$py314" -m venv "$VENV_DIR"
        "$VENV_PYTHON" -m pip install --upgrade pip >/dev/null
        "$VENV_PYTHON" -m pip install -r "$HESTIA_REPO/requirements.txt"
    elif ! "$VENV_PYTHON" -B -c 'import aiohttp, sqlalchemy, alembic, pydantic, cryptography' 2>/dev/null; then
        echo "Installing hestia requirements into $VENV_DIR..."
        "$VENV_PYTHON" -m pip install -r "$HESTIA_REPO/requirements.txt"
    fi
}

config_hash() {
    if [[ -f "$MONTH_CFG_FILE" ]]; then
        shasum -a 256 "$MONTH_CFG_FILE" | awk '{print $1}'
    else
        printf 'none\n'
    fi
}

export_runtime_env() {
    # Only what is set below reaches hestia: no inherited push keys, integrations or remote binds.
    # HESTIA_REPO is this script's own input; the port inputs were copied at the top.
    local name
    for name in $(compgen -e HESTIA_ || true); do
        [[ "$name" == HESTIA_REPO ]] || unset "$name"
    done

    # Opt-in QR sign-in UAT: hestia issues QR codes only for an https public origin reached through a
    # trusted proxy. UAT_QR=1 pins both to the loopback TLS terminator (start it with UAT_TLS_FORWARDED=1).
    if [[ "${UAT_QR:-}" == 1 ]]; then
        export HESTIA_PUBLIC_ORIGIN="https://127.0.0.1:$TLS_PORT"
        export HESTIA_BUDGET_TRUSTED_PROXY_CIDRS="127.0.0.1/32"
    fi

    export PYTHONDONTWRITEBYTECODE=1
    export PYTHONPATH="$HESTIA_REPO"
    export HESTIA_DEVSTACK_DATA_DIR="$DATA_DIR"

    export HESTIA_PERSIST="sqlite"
    export HESTIA_DB="$DATA_DIR/hestia.db"
    export HESTIA_AUTH_USERS_FILE="$DATA_DIR/users.json"
    export HESTIA_REGISTRY="$DATA_DIR/registry.json"
    export HESTIA_AUTOMATIONS="$DATA_DIR/automations.json"
    export HESTIA_BUDGET_CONSENT_DIR="$CONSENT_DIR"

    export HESTIA_MODE="standalone"
    # Synthetic A/C signal names (no gateway, display only) so the Home A/C card renders.
    export HESTIA_KLIMA_IR="$SCRIPT_DIR/klima.ir"
    export HESTIA_WEB_HOST="$WEB_HOST"
    export HESTIA_WEB_PORT="$WEB_PORT"
    export HESTIA_LISTEN_HOST="$LISTEN_HOST"
    export HESTIA_LISTEN_PORT="$LISTEN_PORT"
    export HESTIA_CONTROL_HOST="$CONTROL_HOST"
    export HESTIA_CONTROL_PORT="$CONTROL_PORT"

    export HESTIA_SESSION_SECRET
    HESTIA_SESSION_SECRET="$(<"$SESSION_SECRET_FILE")"
    export HESTIA_BUDGET_RULE_KEY_FILE="$RULE_KEY_FILE"

    export HESTIA_BUDGET_HTTP_ENABLED="1"
    export HESTIA_BUDGET_ANALYTICS_ENABLED="1"
    export HESTIA_BUDGET_RECEIPTS_ENABLED="1"

    if [[ -s "$MONTH_CFG_FILE" ]]; then
        export HESTIA_BUDGET_MONTH_CONFIG
        HESTIA_BUDGET_MONTH_CONFIG="$(tr -d '\n' < "$MONTH_CFG_FILE")"
    fi
}

read_running_pid() {
    if [[ ! -f "$PID_FILE" ]]; then
        return 1
    fi
    local pid
    pid="$(tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true)"
    if [[ -z "$pid" || ! "$pid" =~ ^[0-9]+$ ]]; then
        rm -f "$PID_FILE"
        return 1
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
        rm -f "$PID_FILE"
        return 1
    fi
    local cmdline
    cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    if [[ "$cmdline" != *"hestia"* ]]; then
        rm -f "$PID_FILE"
        return 1
    fi
    printf '%s\n' "$pid"
}

cmd_up() {
    ensure_venv
    ensure_dirs_and_secrets

    local existing_pid
    if existing_pid="$(read_running_pid)"; then
        if [[ "${UAT_QR:-}" == 1 ]]; then
            echo "error: already running (pid $existing_pid); run down first, then UAT_QR=1 local-up" >&2
            return 1
        fi
        echo "hestia devstack is already running (pid $existing_pid) on http://$WEB_HOST:$WEB_PORT"
        return 0
    fi

    # hestia/web.py serves 404 on / when ui/dist is absent, and all /api/* routes work without UI build.
    export_runtime_env
    config_hash > "$RUNNING_CFG_HASH_FILE"

    cd "$DEVSTACK_DIR"
    : > "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    nohup "$VENV_PYTHON" -B -m hestia < /dev/null >> "$LOG_FILE" 2>&1 &
    local pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"

    local attempt=0
    local max_attempts=50
    while (( attempt < max_attempts )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "error: hestia failed to stay running; tail of $LOG_FILE:" >&2
            tail -n 30 "$LOG_FILE" >&2 || true
            rm -f "$PID_FILE" "$RUNNING_CFG_HASH_FILE"
            return 1
        fi
        if curl -q --noproxy '*' -sf --max-time 3 "http://$WEB_HOST:$WEB_PORT/api/auth/features" >/dev/null 2>&1; then
            echo "hestia devstack started (pid $pid) at http://$WEB_HOST:$WEB_PORT"
            return 0
        fi
        sleep 0.2
        attempt=$((attempt + 1))
    done

    echo "error: timed out waiting for http://$WEB_HOST:$WEB_PORT/api/auth/features; tail of $LOG_FILE:" >&2
    tail -n 30 "$LOG_FILE" >&2 || true
    cmd_down || true
    return 1
}

cmd_down() {
    local pid
    if ! pid="$(read_running_pid)"; then
        rm -f "$RUNNING_CFG_HASH_FILE"
        echo "hestia devstack is not running"
        return 0
    fi

    kill -TERM "$pid" 2>/dev/null || true
    local attempt=0
    while (( attempt < 50 )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$PID_FILE" "$RUNNING_CFG_HASH_FILE"
            echo "hestia devstack stopped (pid $pid)"
            return 0
        fi
        sleep 0.2
        attempt=$((attempt + 1))
    done

    echo "warning: pid $pid did not exit on SIGTERM; sending SIGKILL" >&2
    kill -KILL "$pid" 2>/dev/null || true
    rm -f "$PID_FILE" "$RUNNING_CFG_HASH_FILE"
    echo "hestia devstack killed (pid $pid)"
}

read_tunnel_pid() {
    [[ -f "$TUNNEL_PID_FILE" ]] || return 1
    local pid
    pid="$(tr -d '[:space:]' < "$TUNNEL_PID_FILE")"
    if [[ ! "$pid" =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null || [[ "$(ps -p "$pid" -o command= 2>/dev/null)" != *cloudflared* ]]; then
        rm -f "$TUNNEL_PID_FILE" "$TUNNEL_URL_FILE"
        return 1
    fi
    printf '%s\n' "$pid"
}

cmd_tunnel_up() {
    [[ "${DEVSTACK_CONFIRM_PUBLIC_TUNNEL:-0}" == "1" ]] || {
        echo "error: tunnel-up opens a public trycloudflare.com URL; set DEVSTACK_CONFIRM_PUBLIC_TUNNEL=1 after explicit owner approval" >&2
        return 2
    }
    ensure_devstack_home
    mkdir -p "$DATA_DIR"
    command -v cloudflared >/dev/null || { echo "error: cloudflared not installed" >&2; return 1; }
    local pid
    if pid="$(read_tunnel_pid)"; then
        echo "tunnel already running (pid $pid): $(cat "$TUNNEL_URL_FILE" 2>/dev/null)"
        return 0
    fi
    : > "$TUNNEL_LOG_FILE"
    chmod 600 "$TUNNEL_LOG_FILE"
    nohup cloudflared tunnel --no-autoupdate --url "http://$WEB_HOST:$WEB_PORT" < /dev/null >> "$TUNNEL_LOG_FILE" 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$TUNNEL_PID_FILE"
    local attempt=0 url=""
    while (( attempt < 450 )); do
        kill -0 "$pid" 2>/dev/null || { echo "error: cloudflared exited; tail of $TUNNEL_LOG_FILE:" >&2; tail -n 20 "$TUNNEL_LOG_FILE" >&2; rm -f "$TUNNEL_PID_FILE"; return 1; }
        url="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$TUNNEL_LOG_FILE" | head -n1 || true)"
        # Probe via a public resolver with --resolve: querying the local resolver before the
        # name exists caches NXDOMAIN on the Mac (and so in the iOS simulator) for minutes.
        local host="${url#https://}" ip=""
        [[ -n "$url" ]] && ip="$(dig +short @1.1.1.1 "$host" A 2>/dev/null | grep -E '^[0-9.]+$' | head -n1 || true)"
        if [[ -n "$ip" ]] && curl -sf --max-time 5 --resolve "$host:443:$ip" "$url/api/auth/features" >/dev/null 2>&1; then
            printf '%s\n' "$url" > "$TUNNEL_URL_FILE"
            echo "tunnel up (pid $pid): $url"
            return 0
        fi
        sleep 0.4
        attempt=$((attempt + 1))
    done
    echo "error: tunnel did not become reachable${url:+ ($url)}" >&2
    cmd_tunnel_down || true
    return 1
}

cmd_tunnel_down() {
    local pid
    if ! pid="$(read_tunnel_pid)"; then
        echo "tunnel is not running"
        return 0
    fi
    kill -TERM "$pid" 2>/dev/null || true
    local attempt=0
    while (( attempt < 25 )) && kill -0 "$pid" 2>/dev/null; do sleep 0.2; attempt=$((attempt + 1)); done
    kill -KILL "$pid" 2>/dev/null || true
    rm -f "$TUNNEL_PID_FILE" "$TUNNEL_URL_FILE"
    echo "tunnel stopped (pid $pid)"
}

ensure_local_ca() {
    mkdir -p "$TLS_DIR"; chmod 700 "$TLS_DIR"
    if [[ ! -s "$TLS_DIR/ca.key" || ! -s "$TLS_DIR/ca.crt" ]]; then
        (umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 825 -sha256 \
            -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" \
            -subj "/CN=Vesta UAT Local Dev CA" \
            -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -addext "subjectKeyIdentifier=hash" >/dev/null 2>&1)
    fi
    if [[ ! -s "$TLS_DIR/leaf.key" || ! -s "$TLS_DIR/leaf.crt" || "$TLS_DIR/ca.crt" -nt "$TLS_DIR/leaf.crt" ]]; then
        (umask 077
         openssl req -newkey rsa:2048 -nodes -keyout "$TLS_DIR/leaf.key" -out "$TLS_DIR/leaf.csr" -subj "/CN=localhost" >/dev/null 2>&1
         printf 'subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n' > "$TLS_DIR/leaf.ext"
         openssl x509 -req -in "$TLS_DIR/leaf.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial \
             -days 397 -sha256 -extfile "$TLS_DIR/leaf.ext" -out "$TLS_DIR/leaf.crt" >/dev/null 2>&1
         rm -f "$TLS_DIR/leaf.csr")
    fi
    chmod 600 "$TLS_DIR"/*.key
    chmod 644 "$TLS_DIR/ca.crt" "$TLS_DIR/leaf.crt"
}

pid_lstart() {
    LC_ALL=C TZ=UTC ps -p "$1" -o lstart= 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

is_our_tls_proxy() {
    local pid="$1" expected_lstart="${2:-}" cmd actual_lstart
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    cmd="$(ps -p "$pid" -o command= 2>/dev/null)" || return 1
    [[ "$cmd" == *tls_proxy.py* && "$cmd" == *"$TLS_DIR/leaf.crt"* ]] || return 1
    if [[ -n "$expected_lstart" ]]; then
        actual_lstart="$(pid_lstart "$pid")"
        [[ "$actual_lstart" == "$expected_lstart" ]] || return 1
    fi
    return 0
}

read_tls_pid_entry() {
    [[ -f "$TLS_PID_FILE" ]] || return 1
    local pid="" lstart=""
    {
        IFS= read -r pid || true
        IFS= read -r lstart || true
    } < "$TLS_PID_FILE"
    pid="${pid//[[:space:]]/}"
    if ! is_our_tls_proxy "$pid" "$lstart"; then
        rm -f "$TLS_PID_FILE"
        return 1
    fi
    printf '%s\n%s\n' "$pid" "$lstart"
}

read_tls_pid() {
    local entry
    entry="$(read_tls_pid_entry)" || return 1
    printf '%s\n' "${entry%%$'\n'*}"
}

cmd_tls_up() {
    ensure_venv
    ensure_local_ca
    local pid lstart
    if pid="$(read_tls_pid)"; then
        if [[ "${UAT_TLS_FORWARDED:-0}" == "1" ]]; then
            echo "error: tls is already running (pid $pid); run tls-down before restarting with UAT_TLS_FORWARDED=1" >&2
            return 1
        fi
        echo "tls already running (pid $pid): https://127.0.0.1:$TLS_PORT"
        return 0
    fi
    : > "$TLS_LOG_FILE"; chmod 600 "$TLS_LOG_FILE"
    nohup "$VENV_PYTHON" -B "$SCRIPT_DIR/tls_proxy.py" "$TLS_DIR/leaf.crt" "$TLS_DIR/leaf.key" "$TLS_PORT" "$WEB_PORT" \
        < /dev/null >> "$TLS_LOG_FILE" 2>&1 &
    pid=$!
    lstart="$(pid_lstart "$pid")"
    printf '%s\n%s\n' "$pid" "$lstart" > "$TLS_PID_FILE"
    local attempt=0
    while (( attempt < 50 )); do
        if curl -q --noproxy '*' -sf --max-time 3 --cacert "$TLS_DIR/ca.crt" "https://127.0.0.1:$TLS_PORT/api/auth/features" >/dev/null 2>&1; then
            echo "tls up (pid $pid): https://127.0.0.1:$TLS_PORT and https://localhost:$TLS_PORT (CA: $TLS_DIR/ca.crt)"
            return 0
        fi
        sleep 0.2; attempt=$((attempt + 1))
    done
    echo "error: TLS terminator not reachable; tail of $TLS_LOG_FILE:" >&2
    tail -n 20 "$TLS_LOG_FILE" >&2 || true
    cmd_tls_down || true
    return 1
}

cmd_tls_down() {
    local entry pid lstart
    if ! entry="$(read_tls_pid_entry)"; then
        echo "tls is not running"
        return 0
    fi
    pid="${entry%%$'\n'*}"
    lstart="${entry#*$'\n'}"
    [[ "$lstart" != "$pid" ]] || lstart=""
    if [[ -z "$lstart" ]]; then
        lstart="$(pid_lstart "$pid" || true)"
    fi
    if [[ -n "$lstart" ]] && is_our_tls_proxy "$pid" "$lstart"; then
        kill -TERM "$pid" 2>/dev/null || true
    fi
    local attempt=0
    while [[ -n "$lstart" ]] && (( attempt < 25 )) && is_our_tls_proxy "$pid" "$lstart"; do sleep 0.2; attempt=$((attempt + 1)); done
    if [[ -n "$lstart" ]] && is_our_tls_proxy "$pid" "$lstart"; then kill -KILL "$pid" 2>/dev/null || true; fi
    rm -f "$TLS_PID_FILE"
    echo "tls stopped (pid $pid)"
}

cmd_status() {
    local pid
    if ! pid="$(read_running_pid)"; then
        echo "status: stopped"
        return 1
    fi

    local features
    if features="$(curl -q --noproxy '*' -sf "http://$WEB_HOST:$WEB_PORT/api/auth/features" 2>/dev/null)"; then
        echo "status: healthy"
        echo "pid: $pid"
        echo "url: http://$WEB_HOST:$WEB_PORT"
        local tpid
        if tpid="$(read_tunnel_pid)"; then
            echo "tunnel: $(cat "$TUNNEL_URL_FILE" 2>/dev/null) (pid $tpid)"
        else
            echo "tunnel: down"
        fi
        echo "features: $features"
        if [[ -f "$CRED_FILE" ]]; then
            echo "credentials: present ($CRED_FILE)"
        else
            echo "credentials: not seeded yet (run: $0 seed)"
        fi
        return 0
    fi

    echo "status: unhealthy (pid $pid alive, http://$WEB_HOST:$WEB_PORT/api/auth/features unreachable)"
    return 1
}

cmd_seed() {
    ensure_venv
    ensure_dirs_and_secrets
    export_runtime_env

    cd "$DEVSTACK_DIR"
    "$VENV_PYTHON" -B "$SCRIPT_DIR/seed_budget.py"

    local pid
    if pid="$(read_running_pid)"; then
        local running_hash=""
        if [[ -f "$RUNNING_CFG_HASH_FILE" ]]; then
            running_hash="$(tr -d '[:space:]' < "$RUNNING_CFG_HASH_FILE")"
        fi
        local desired_hash
        desired_hash="$(config_hash)"
        if [[ "$running_hash" != "$desired_hash" ]]; then
            echo "Restarting running server (pid $pid) to apply HESTIA_BUDGET_MONTH_CONFIG..."
            cmd_down
            cmd_up
        fi
    fi
}

case "${1:-}" in
    up)
        cmd_up
        cmd_seed
        cmd_tls_up
        ;;
    local-up)
        cmd_up
        ;;
    down)
        cmd_tunnel_down
        cmd_tls_down
        cmd_down
        ;;
    tunnel-up)
        cmd_tunnel_up
        ;;
    tunnel-down)
        cmd_tunnel_down
        ;;
    tls-up)
        cmd_tls_up
        ;;
    tls-down)
        cmd_tls_down
        ;;
    status)
        cmd_status
        ;;
    seed)
        cmd_seed
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
