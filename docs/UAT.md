# UAT flow (opt-in XCUITest)

`VestaUATTests` walks the app against a **local** dev hestia and saves one
screenshot per screen, so iOS and Android can be compared side by side. It is
not part of `make test`, the `Vesta` scheme or CI. It runs only through
`make uat` / `scripts/uat.sh` (scheme `VestaUAT`, build configuration `UAT`).

The `UAT` configuration is a Debug-type configuration that adds the `VESTA_UAT`
compilation condition. Only it compiles in the app's UAT seams
(`Vesta/Services/UATSeam.swift`: the sign-in hook in `ConnectView`, the
receipt-text fixture in `ReceiptScanView`, a fixed account name on Home, and the `device-tokens` /
`session-jtis` handoff recorders). Debug and Release builds don't contain
them; only the seams' side-effect-free checks are in every build, for unit tests.

## Prerequisites

- A hestia checkout at `~/projects/hestia` (or `HESTIA_REPO`) and Python 3.14.
- The local dev stack is running and seeded: `scripts/devstack/devstack.sh up`
  (`seed` creates the synthetic fixture account and writes its credentials file). Its data, database and
  generated secrets stay in `~/uat/vesta-dev` (or `DEVSTACK_HOME`), never in the repository.
- For the alarm screens: `scripts/uat-alarm/uatctl.sh seed users`, then `scripts/uat-alarm/uatctl.sh seed reset`.
  They add synthetic household members, devices and events. The fixture account gets no presence device, because the
  Household list would show its login and the credential scan would reject the run.
- The local TLS terminator is up (`up` starts it too): `scripts/devstack/devstack.sh tls-up`. It serves
  `https://127.0.0.1:8443` (its certificate carries `127.0.0.1` and `::1` SANs) and
  writes its CA to `~/uat/vesta-dev/data/tls/ca.crt`. HTTPS through that CA is the only
  supported transport; plain http and the name `localhost` are refused.
- A dedicated, **Shutdown** simulator, given by its concrete UDID (`xcrun simctl list devices`).
  The script takes a per-device lock (`/tmp/vesta-sim-<uid>/<udid>.lock`, shared with `scripts/e2e-receipts.sh`), **erases** the
  simulator, boots it, and on exit (failed run or not) shuts it down and erases it again.
  A booted simulator is refused, and there is no opt-out (`UAT_RESET=0` is refused).
- `zstd`, `openssl`, `curl` and `python3` installed, and `xcodegen` (`make uat` runs
  `make setup` first). Only one `xcodebuild` runs at a time on the host; the script
  waits for any running one.
- If the devstack's receipt-device slots are full, Review receipts disappears from
  Home. Revoke the devstack's stale device tokens first (devstack database only):
  `scripts/uat-alarm/uatctl.sh seed free-slots`.

## Run

```sh
UAT_DEVICE_UDID=<sim-udid> \
UAT_CREDENTIALS_FILE=~/uat/vesta-dev/data/credentials \
UAT_CA_CERT=~/uat/vesta-dev/data/tls/ca.crt \
UAT_OUT_DIR=~/uat/out/ios \
make uat
```

| Variable | Meaning |
|---|---|
| `UAT_DEVICE_UDID` | Concrete UDID of a dedicated, Shutdown simulator (required; names are refused) |
| `UAT_CREDENTIALS_FILE` | The devstack's credentials file (required): `HESTIA_USER=…` / `HESTIA_PASSWORD=…` of the **synthetic fixture account**, a regular file you own, mode `0600` |
| `UAT_OUT_DIR` | Host directory for the output (required; no symlink anywhere in the path; must not already hold `*-ios.png` or `skipped-ios.txt`) |
| `UAT_CA_CERT` | The devstack CA (required). The probe, the test and the app trust TLS only through it; it is also added to the simulator keychain |
| `UAT_BASE_URL` | Default `https://127.0.0.1:8443`. `https` to a literal loopback IP only (`127.0.0.0/8` or `::1`) |
| `UAT_DEVSTACK_DB` | Optional path to the devstack SQLite database (default `$HOME/uat/vesta-dev/data/hestia.db`): a regular file you own, no symlinks; opened read-only after the run to confirm session revocation and that the alarm is not armed |
| `UAT_RESULT_BUNDLE` | Optional **new** path (must not exist, ends in `.xcresult`) to keep the result bundle; kept only after a clean credential scan |
| `UAT_APPEARANCE` | `light` (default) or `dark`: the simulator's appearance for the whole run |
| `UAT_ALARM_PLAN` | Optional: `main`, `refusals`, `expiry`, or `all`. Runs `VestaAlarmUATTests` instead of the default parity walk (`VestaUATFlowTests`). Requires `UAT_ALARM_CONTROL_DIR` |
| `UAT_ALARM_CONTROL_DIR` | Private `0700` host directory (no symlinks) shared with `scripts/uat-alarm/uatctl.sh seed watch`; required iff `UAT_ALARM_PLAN` is set |
| `UAT_SCAN_CONTEXT` | `1` prints the masked surroundings of a credential-scan hit (debugging) |

xcodebuild runs under `env -i` with an allowlist: `PATH`, `HOME`, `TMPDIR`, `USER`,
`LOGNAME`, `LANG`, `DEVELOPER_DIR`, and two runner values (xcodebuild passes them on
without the `TEST_RUNNER_` prefix). Those two are the one-time run token and the
path of the handshake file. Nothing else the caller exported reaches the build or the
runner. Its output is captured and printed (as a summary) only after the credential
scan below passes.

### Run handshake (no direct runs)

The scheme can't usefully run outside `scripts/uat.sh`. The script creates a
one-time 256-bit run token and a handshake file in its private temp dir (mode
`0600`). The file holds the token, the base URL and every path the run may use:
the staging dir, the credential snapshot and the CA. The runner gets only the
token and the file's path.

- The test checks, before writing anything or launching the app, that the file is
  a regular 0600 file it owns and that its token matches. It then takes every path
  from the file, so it writes only into the wrapper's staging dir.
- The app checks, in UAT builds and before anything else (`VestaApp.init`), that its
  launch environment holds the same token as the file. Otherwise it stops with a
  fatal error, before it could restore a session or contact any backend.
- On the test's first launch the app also clears its saved settings and keychain
  items, so no earlier session or origin is used.

## Output

```
$UAT_OUT_DIR/
  01-server-address-ios.png
  02-what-is-hestia-ios.png
  …
  42-alarm-devices-ios.png
  skipped-ios.txt          # "NN-screen<TAB>reason" for every screen without a PNG
```

Each PNG is also attached to the test result (`XCTAttachment`, kept always).

Canonical screens, in iOS navigation order (Home toolbar: Review receipts,
Budget, Add receipt or Pair iPhone, Alarm, Calendar, Settings):

| NN | Screen | Notes |
|---|---|---|
| 01 | server-address | Fresh launch, onboarding |
| 02 | what-is-hestia | "What is this?" sheet |
| 03 | connect-failed | Failure card, from an unreachable loopback port (`https://127.0.0.1:9`) |
| 04 | login | Empty fields; the run then relaunches and the UAT seam signs in |
| 05 | login-qr-scanner | Skipped: needs a camera |
| 06 | login-qr-confirm | Skipped: needs a scanned code |
| 07 | home | Rooms, top |
| 08 | home-ac | A/C card |
| 09 | home-whole-home | Whole home card |
| 10 | home-rooms | Room cards |
| 11 | home-viewer | Skipped: needs a second (viewer) account |
| 12 | receipts-review | Receipts list |
| 13 | receipts-review-detail | First receipt |
| 14 | receipts-transaction-picker | Opened, then cancelled |
| 15 | receipts-evidence-confirm | Alert shown, then cancelled |
| 16 | receipts-group | Group sheet |
| 17 | receipts-groups-list | Confirmed receipt groups |
| 18 | budget | Month |
| 19 | budget-currency-menu | Menu opened, nothing chosen |
| 20 | budget-analytics | Total card |
| 21 | budget-transactions | Transactions card |
| 22 | budget-category | Category drill-down |
| 23 | budget-error | Skipped: needs a forced error |
| 24 | pair-device | From Home when unpaired, otherwise Settings → Pair again; cancelled |
| 25 | pair-qr-scanner | Skipped: needs a camera |
| 26 | add-receipt | Capture options |
| 27 | add-receipt-long | Empty multi-photo staging (photos need a camera or library) |
| 28 | add-receipt-text | Synthetic receipt text from the UAT seam ("Paste text" never reads the pasteboard) |
| 29 | add-receipt-review | Parsed review form. "Read receipt" makes a draft that Cancel abandons; Save is never tapped |
| 30 | add-receipt-saved | Skipped: would save a receipt |
| 31 | calendar | Agenda |
| 32 | calendar-group-menu | Menu opened, nothing chosen |
| 33 | calendar-empty | Only when the agenda is empty |
| 34 | settings | |
| 35 | settings-language | Menu opened, nothing chosen |
| 36 | settings-unpair | Paired Receipts section; Unpair is never tapped |
| 37 | signed-out | After Sign out (taken last) |
| 38 | relaunch-persisted | Terminate + relaunch while signed in, before sign-out |
| 39 | alarm | Taken after Calendar. The fixture account must have no presence device of its own: the Household list would show its login, and the credential scan then rejects the run |
| 40 | alarm-arm-confirm | "Arm" is tapped |
| 41 | alarm-armed | Disarmed again at once; the run fails if that doesn't work |
| 42 | alarm-devices | Presence devices; nothing is removed |

A screen the seed can't reach is skipped with a logged reason, not a failure.
The run fails only when the core path breaks: a non-loopback `UAT_BASE_URL` or no
hestia answering there, no Connect screen, a signed-in session already present at
launch, no login screen, sign-in doesn't reach Home (unreadable credentials file,
or not the fixture account), the session doesn't survive a relaunch, the devstack's
alarm is still armed afterwards (the script reads the mode from `UAT_DEVSTACK_DB`), or
sign-out doesn't return to the login/server screen.

## Parity rule

iOS is the reference. Android captures the same screens with the same `NN-<screen>`
names (`NN-<screen>-android.png`, `skipped-android.txt`), so each pair lines up
1:1. Numbers are fixed: a skipped screen leaves a gap and nothing is renumbered.
A new screen gets the next free number on both platforms.

## Session and pairing ownership

The run owns its session and its receipt pairing. It starts from an erased
simulator, signs in as the synthetic fixture account (which pairs this simulator
for receipts as a new device), and finally signs out. Sign-out revokes the receipt
device token of the current session, which is the device this run created, so no
pairing made outside the run is touched. The test refuses to start if a signed-in
session is already on screen at launch instead of signing it out.

If the run fails after signing in, the test's teardown relaunches the app and
signs out through Settings, revoking this run's session and pairing on the
server.

Before the simulator is erased, the script runs two post-run cleanup checks against
the local devstack (on every exit path once the test has started, including an
interrupted run):

1. **Receipt device tokens (and wrapper-side self-revoke):**
   - In the UAT configuration, the app appends each receipt device token it stores as
     `<token_id>\t<token>` to `device-tokens` (mode `0600`) next to the handshake file,
     in the script's private temp dir. That covers the current token and every side list
     (pending revocations, rotation journal, rollback quarantine, untrusted exchanges),
     so a token that a rotation parks during sign-out is still checked. It does this
     only with a valid run token, and never logs them.
   - The script sends `POST /api/budget/receipts/list` with each token, over https to
     the pinned loopback origin, trusting only the devstack CA, with no proxy and no
     redirect. Each request must get a `401` whose hestia error code is
     `device_token_revoked`. Only that token-specific answer proves revocation; a
     generic `401` (another server or proxy, an unknown token) does not. That route
     accepted the token during the run (it loads Review receipts, screen 12).
   - If any token gets any answer other than `401` with `device_token_revoked`, the
     wrapper attempts to revoke that leftover token itself by sending
     `POST /api/budget/receipts/device-token/revoke` with `{"token_id": "<id>"}` and
     that token as `Authorization: Bearer <token>` over the same pinned-CA connection,
     then re-checks `/api/budget/receipts/list`.
   - Even when the wrapper successfully revokes every leftover token, the run still
     fails with `cleanup UNCONFIRMED: app did not revoke; wrapper revoked N token(s)`
     (exit 4), because the app failed to clean up. If the wrapper revoke or re-check
     also fails, the script prints the underlying failure plus a manual hint and exits 4.
   - A token is passed only in the request header, never in argv or output. The tokens
     are added to the credential scan's secrets, and the file is deleted with the temp
     dir.
   - No token file or a file that isn't private also fails the run with
     `cleanup UNCONFIRMED` (exit 4).

2. **Server-side session revocation (`UAT_DEVSTACK_DB`):**
   - In the UAT configuration, when login establishes a session (`AppState.commitLogin`),
     the app extracts only the session `jti` from the hestia v2 session envelope (never
     the session token itself) and appends it to `session-jtis` (mode `0600`) next to
     the handshake file in the script's private temp dir. It does this only with a
     valid run token and never logs the id or token.
   - Before starting `xcodebuild`, the script records the wall-clock start timestamp.
   - After the run, `verify_session_revoked` reads `session-jtis` (requiring a private
     `0600` regular file owned by you, at least one recorded `jti`, and every line
     matching `[A-Za-z0-9_-]{22}`), opens `UAT_DEVSTACK_DB` (default
     `$HOME/uat/vesta-dev/data/hestia.db`, re-checked for no symlinks, regular file,
     owned by you) strictly **read-only** (`sqlite3` URI `mode=ro`; never writes to
     the database), and checks `auth_session_revocations` via a parameterised query
     for a row matching `jti = ?`, the snapshotted fixture username (`HESTIA_USER`,
     compared inside Python and never printed), and `revoked_at >= start - 5`
     (5-second skew allowance) for every recorded `jti` of this run.
   - If `session-jtis` is missing, empty, non-private, or holds an invalid `jti`, if
     no matching row exists for this run's `jti`, or if the `auth_session_revocations`
     table is missing (an older hestia), the script fails closed with
     `cleanup UNCONFIRMED: ...` (exit 4). Another session's logout for the same
     fixture user cannot satisfy this check. (`scripts/test-uat-session-revocation.sh`
     self-tests `verify_session_revoked` against synthetic SQLite databases.)

The device counts as owned by the run from the moment it is confirmed Shutdown.
From then on, the exit trap shuts it down and erases it. A failed erase is fatal
(exit 5) and keeps the lock, so nobody reuses a device that wasn't cleaned. The
lock is released last.

### Exit codes

| Code | Meaning |
|---|---|
| `0` | `VestaUATTests` passed, device-token and session revocations confirmed, credential scan clean, and output published to `UAT_OUT_DIR` |
| `1` | Invalid inputs/preconditions, devstack probe failed, simulator lock/prep failed, or publish failed |
| `3` | Credential scan failed or incomplete; nothing published and temp artifacts deleted |
| `4` | Post-run `cleanup UNCONFIRMED` (app left device token(s) unrevoked — even if wrapper revoked them — wrapper revoke failed, or this run's `jti` / `auth_session_revocations` row missing); simulator still erased |
| `5` | Simulator erase failed; lock retained so the uncleaned device is not reused |
| Other non-zero | `xcodebuild` test failure after cleanup confirmation and clean credential scan (or `130` on `INT`/`TERM`/`HUP` when cleanup and erase both succeeded) |

## Credential rule

- Sign in only to the local devstack, over https to a literal loopback IP, with TLS
  trusted only through the devstack CA. Never `localhost` by name, plain http, a
  tunnel, a LAN host or a public host. This is checked in three places, and a direct
  scheme run is refused outright (see Run handshake):
  1. `scripts/uat.sh` parses `UAT_BASE_URL` structurally. Before the run it probes
     `/api/auth/features` with curl: https only, trusting only the devstack CA, no
     proxy, no redirect, and expecting a 200 hestia answer. That CA's key exists only
     in the devstack, so a server trusted through it is the devstack; that is the
     devstack-only marker. The script also checks that the credentials file holds the
     synthetic fixture account, by SHA-256 of the user name `seed_budget.py` seeds;
     the name never prints.
  2. The test, before launching the app, repeats that origin check and the probe from
     inside the simulator: pinned to the CA, no proxy, and redirects refused.
  3. The app (UAT builds) pins every TLS connection to the CA named in its launch
     environment and to a literal loopback IP (`UATTrust`, used by every hestia
     URLSession delegate), and uses no proxy. It signs in only if its active origin
     equals the origin the test named and is pinned this way, only with the pinned CA
     loaded, and only if the file's user is the fixture account (same digest).
     Otherwise it does nothing.
- Never print, log, commit or attach the credentials file or its values. The script
  snapshots the file once into its private temp dir (mode `0600`, deleted on exit) and
  uses that snapshot for both the sign-in and the scan. Only the snapshot's path is
  passed on. The test relaunches the app with `VESTA_UAT_CREDENTIALS_FILE=<path>` and
  `VESTA_UAT_ORIGIN=<origin>` in its launch environment, and the seam signs in once
  without putting either value into a text field. The test never types or reads a
  value, and no field holds one. XCTest can still write a whole screen's texts into its
  diagnostics, and the scan refuses the run if it finds the account's name there. So UAT
  builds show a fixed name on Home, and the account must have no presence device of its
  own, because the alarm's household list would show its login. The scan
  can't read names in a screenshot's pixels.
- The receipt text for 28/29 is synthetic and comes from the launch environment
  (`VESTA_UAT_RECEIPT_TEXT`). In the UAT configuration "Paste text" uses only that
  fixture and does nothing without it, so the pasteboard is never read. The test
  checks that the editor holds exactly the fixture.
- The wrapper fails closed. After the run it scans the xcodebuild console log, the
  result bundle and the staged output for the user name and password (also JSON-,
  HTML-, URL-escaped and UTF-16 forms). The bundle is scanned raw, with every zstd
  frame of its object store decompressed, and through `xcresulttool` exports of the
  summary, tests, activities and test details per test, every log the bundle
  advertises, attachments and diagnostics. A hit fails the run with exit code 3 and
  names the file but never the value. So does any of these:
  - a missing bundle;
  - missing availability metadata or a missing action log;
  - an export that is missing or unparseable, or lacks the fields it always has: the
    summary's result and at least one test, the test list, this run's test
    identifier and runs in activities and test details, a non-empty log object;
  - an attachments manifest that lists no file, or lists one that wasn't exported;
  - a compression header that can't be read;
  - a failed decompression, `find` or read;
  - a category with nothing scanned (console log, bundle, exports, staged output);
  - no staged screenshot, or no staged (non-empty) skip report.

  To find what wrote a hit, rerun
  with `UAT_SCAN_CONTEXT=1`, which prints the surrounding text with every credential
  form masked.
- Screenshots and the skip report are written to a private staging dir and moved to
  `UAT_OUT_DIR` only after a clean scan. A failed scan publishes nothing. At publish
  time the destination is checked again: no symlink in its path, a directory you
  own, still without iOS output. Every move is no-clobber and checked.
- The result bundle, log, staging dir and snapshot live in a run-owned temp dir that is
  deleted on exit; only that dir is ever removed. If you keep a bundle with
  `UAT_RESULT_BUNDLE`, treat it as sensitive and don't share it.
- Screens and docs use synthetic seed data only; use `https://hestia.example` as the
  placeholder origin anywhere outside the local run.

## Extended alarm scenarios (`UAT_ALARM_PLAN`)

`VestaAlarmUATTests` sits beside `VestaUATFlowTests` in `VestaUATTests` and exercises
extended alarm flows that require server-side state mutations or simulated faults:
permission gating (`none` / `presence` / `view` / `full`), arm/disarm/automatic mode
taps, single-event acknowledgement and persistence, 3-page `Load more` pagination,
pull-to-refresh and live `0x7e` door-open events, presence device removal (including
auto-arming when removing the last device at home, empty list, and 404 unsupported),
presence/notifications Settings toggles, Polish alarm/device/settings screens,
refused writes (`write-403`) and live grant withdrawal, and server-side `401` session
expiry (`revoke-next`).

The default `make uat` runs `VestaUATFlowTests` only. To run `VestaAlarmUATTests`:

1. Start the local devstack without its default TLS proxy, then start the alarm fault
   proxy (which serves `https://127.0.0.1:8443` using the devstack leaf certificate):
   ```sh
   scripts/uat-alarm/uatctl.sh stack local-up
   scripts/uat-alarm/uatctl.sh stack seed
   scripts/uat-alarm/uatctl.sh stack tls-down
   scripts/uat-alarm/uatctl.sh seed users
   scripts/uat-alarm/uatctl.sh seed reset
   scripts/uat-alarm/uatctl.sh proxy
   ```
2. Create a private `0700` control directory (no symlinks) and start the host watcher
   with the target simulator UDID:
   ```sh
   mkdir -m 700 ~/uat/alarm-control
   scripts/uat-alarm/uatctl.sh seed watch ~/uat/alarm-control <sim-udid>
   ```
3. Run `make uat` with `UAT_ALARM_PLAN` (`main`, `refusals`, `expiry`, or `all`) and
   `UAT_ALARM_CONTROL_DIR`:
   ```sh
   UAT_DEVICE_UDID=<sim-udid> \
   UAT_CREDENTIALS_FILE=~/uat/vesta-dev/data/credentials \
   UAT_CA_CERT=~/uat/vesta-dev/data/tls/ca.crt \
   UAT_OUT_DIR=~/uat/out/ios-alarm \
   UAT_ALARM_PLAN=all \
   UAT_ALARM_CONTROL_DIR=~/uat/alarm-control \
   make uat
   ```

The run enforces the same handshake, TLS CA pinning, post-run alarm-disarmed check,
device-token and session `jti` revocation checks, simulator erase, and fail-closed
credential scan as the default flow. Screenshots are numbered `43`–`81` (after
canonical parity screen `42-alarm-devices`), and `alarm-report-ios.txt` summarizes
every `PASS`/`FAIL` check (published to `UAT_OUT_DIR` only after the credential scan
passes). A screen that belongs to the plan but was never reached also fails the run.

## Live receipts E2E

`VestaTests/LiveReceiptsE2ETests` is an opt-in end-to-end test that drives Vesta's own
networking (`AppState`, `APIClient`, `GeneratedDevicePairingAPI`, and `ReceiptPairing`)
against the **local** devstack over `https` to a literal loopback IP pinned to the
devstack CA (`127.0.0.1` / `::1` only, never prod or third-party tunnels). It skips
immediately (`XCTSkip`) in `make test` and CI unless invoked via
`scripts/e2e-receipts.sh` / `make e2e-receipts`.

### Run

Start the devstack in password-login mode (`local-up`, `seed`, `tls-up`, without `UAT_QR=1`
— QR mode causes password login via `:8443` to return 400):

```sh
E2E_DEVICE_UDID=<sim-udid> \
E2E_CREDENTIALS_FILE=~/uat/vesta-dev/data/credentials \
E2E_CA_CERT=~/uat/vesta-dev/data/tls/ca.crt \
make e2e-receipts
```

| Variable | Meaning |
|---|---|
| `E2E_DEVICE_UDID` | Concrete UDID of a dedicated, **Shutdown** simulator (`xcrun simctl list devices`); erased before boot and erased again on every exit path |
| `E2E_CREDENTIALS_FILE` | `0600` regular file you own containing `HESTIA_USER=…` / `HESTIA_PASSWORD=…` of the synthetic fixture account (`FIXTURE_USER_SHA256` verified by script and `UATSeam.isFixtureUser`); never prompted or echoed |
| `E2E_CA_CERT` | Devstack CA PEM (`~/uat/vesta-dev/data/tls/ca.crt`), converted to DER and pinned in the test's `URLSession` delegate |
| `E2E_BASE_URL` | Default `https://127.0.0.1:8443` (`https` to a literal loopback IP only) |
| `E2E_SCAN_CONTEXT` | `1` prints masked surroundings of any credential-scan hit |

### Credentials and what it writes and deletes

- `scripts/e2e-receipts.sh` takes a per-UDID lock (`/tmp/vesta-sim-<uid>/<udid>.lock`, shared with `scripts/uat.sh`),
  verifies the simulator is `Shutdown`, erases it before booting, copies
  `E2E_CREDENTIALS_FILE` once into a private (`0700`) temp directory (deleted on exit), and
  passes only the snapshot path and DER CA path via `TEST_RUNNER_*` env vars under `env -i`.
  After `xcodebuild` finishes, it shuts down and erases the simulator (keeping the lock and
  exiting non-zero if erase fails), scans the console log and `.xcresult` bundle (raw,
  zstd-decompressed, and `xcresulttool` exports) fail-closed, and requires `xcresulttool`
  to report `passedTests=1` and `skippedTests=0` for
  `LiveReceiptsE2ETests/testDeviceExchangeParseConfirmDeleteUnpairLogout`.
- On the devstack, the test logs in with the fixture credentials, pairs via
  `device_exchange` (into an in-memory token store), parses a synthetic receipt text (with
  PAN-redaction assertion), confirms the unlinked draft, immediately deletes the confirmed
  receipt, unpairs and asserts the server rejects the revoked device token, and logs out
  the session (asserting the session bearer is revoked). Teardown blocks perform
  resilient cleanup if any step fails midway (re-reading on 409 delete conflicts, revoking
  any active, pending, quarantined, or journaled device tokens, and falling back to
  `remoteLogout` until the server returns `401`).
- Locally on the simulator, `ReceiptPairing.deviceName` stores only a random 32-hex
  install suffix (`receipts-device-name`) in the simulator Keychain while the test runs, and
  `scripts/e2e-receipts.sh` erases the simulator on exit so no session, Keychain item, or
  app data survives.
