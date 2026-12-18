# Vesta Local Hestia Devstack

Isolated local `hestia` development stack on `127.0.0.1` for autonomous Vesta mobile UAT.
Runs directly from `~/projects/hestia` (`PYTHONPATH`, `PYTHONDONTWRITEBYTECODE=1`) without modifying the git checkout or building the web UI (`ui/dist` is optional; `/` returns 404 while `/api/*` routes work normally). All runtime state, SQLite data, secrets, logs, and PIDs live under `~/uat/vesta-dev/data/`.

The scripts are in this repository. Everything they create (venv, database, generated passwords and keys, logs) goes to
`~/uat/vesta-dev`, or to `DEVSTACK_HOME`. Never commit any of it. `HESTIA_REPO` names the hestia checkout (default
`~/projects/hestia`). `up` is loopback only.

**`tunnel-up` puts this server on the public internet. Never run it without the owner's explicit yes, each time.**

hestia gets no inherited `HESTIA_*` variables, so push keys in your shell stay unused. The scripts refuse a directory inside
a git checkout and a database that `devstack.sh` did not create (marker: `data/.vesta-devstack`). If you have an
older devstack database and know that it is synthetic, create that empty file once.

For the alarm, `scripts/uat-alarm/uatctl.sh seed users` and `seed reset` add synthetic members, devices and events
(all commands: the top of `scripts/uat-alarm/alarm_uat.py`).

## Commands

```sh
scripts/devstack/devstack.sh up      # create .venv (Python 3.14) if needed, start 127.0.0.1:8927, seed, and start TLS on 8443
scripts/devstack/devstack.sh seed    # idempotently create test user + synthetic budget data
scripts/devstack/devstack.sh status  # check PID and HTTP /api/auth/features health
scripts/devstack/devstack.sh down    # stop the server, TLS and any tunnel
```

Ports bound (`127.0.0.1` only):
- `127.0.0.1:8927` — HTTP / Vesta API (`HESTIA_WEB_HOST=127.0.0.1`, `HESTIA_WEB_PORT=8927`)
- `127.0.0.1:8926` — local control socket (`HESTIA_CONTROL_HOST=127.0.0.1`)
- `127.0.0.1:8925` — standalone `0x7e` listener (`HESTIA_MODE=standalone`, `HESTIA_LISTEN_HOST=127.0.0.1`)

## Seed Contents

Running `devstack.sh seed` idempotently provisions:
- **User:** `devowner` (`admin` + `budget_owner`, sessions v2 + authz catalog compat enabled via `python -m hestia.auth`). Its random password is written only to `~/uat/vesta-dev/data/credentials` (`0600`) and is never printed.
- **Bank Connection & Accounts (PLN):** 1 synthetic connection (`Example Synthetic Bank`) with 2 selected accounts: `Example Checking` (`current`, suffix `1001`) and `Example Savings` (`savings`, suffix `2002`).
- **Categories, Rules & Limits:** `Salary` (configured in `HESTIA_BUDGET_MONTH_CONFIG`), `Groceries` (with an `1800` PLN monthly spending limit), `Utilities`, `Dining`, `Transport`, and `Entertainment`, plus auto-classification rules, a refund annotation, a one-off labelled expense (`Example Team Lunch`), and an accepted internal transfer.
- **Transactions (36):** Synthetic credits and debits spanning the current and prior 2 months, including 3 recurring monthly debit series (`Sample Stream Media`, `Synthetic Cloud Storage`, `Synthetic Power Co`).
- **Forecast Commitment:** 1 enabled schedule (`Synthetic Apartment Lease`, `1850.00` PLN on day `15`) alongside the detected recurring series.
- **Receipts (3):** 1 confirmed receipt linked to a card purchase (`EXAMPLE MARKET`, `124.50` PLN), 1 confirmed cash receipt (`DEMO BISTRO`, `46.00` PLN), and 1 unconfirmed `draft` receipt (`EXAMPLE MARKET`, `54.20` PLN).

## Connecting Mobile Clients

### iOS Simulator

Connect directly to:

```text
http://127.0.0.1:8927
```

The Vesta iOS build (`Vesta/Info.plist`) enables `NSAppTransportSecurity.NSAllowsLocalNetworking = true`, and `BackendURLStore.canonicalize` accepts `http://` for loopback and LAN hosts (`127.0.0.1`, `localhost`, `.local`, RFC 1918).

### Android Emulator

Forward the emulator loopback port to the host:

```sh
adb -s emulator-5554 reverse tcp:8927 tcp:8927
```

Then target `127.0.0.1:8927` from inside the emulator.

Debug builds of `vesta-android` allow plain http to `127.0.0.1` and `localhost` only
(`app/src/debug/res/xml/network_security_config.xml`). Release builds refuse it; use the TLS terminator (`tls-up`).

## QR sign-in UAT mode

`UAT_QR=1 scripts/devstack/devstack.sh local-up` followed by `UAT_TLS_FORWARDED=1 scripts/devstack/devstack.sh tls-up` sets two things:
- `HESTIA_PUBLIC_ORIGIN=https://127.0.0.1:8443`;
- 127.0.0.1/32 as a trusted proxy, with the TLS terminator in HTTP mode sending `X-Forwarded-Proto: https`.

`/api/auth/features` then advertises `qr_login`.

Limitation: in this mode, password login through 8443 returns 400. Hestia rejects a forwarded client address that equals the trusted proxy, and here both are 127.0.0.1. Generate the QR from a web session on `http://127.0.0.1:8927`. For password-login UAT, use the default mode (`local-up` and `tls-up` without the variables).

Android emulator: `adb -s emulator-5554 reverse tcp:8443 tcp:8443`. Install `data/tls/ca.crt` as a user CA (Settings → Security & privacy → More → Encryption & credentials; the emulator needs a screen lock). Debug builds trust user CAs (vesta-android #57).
