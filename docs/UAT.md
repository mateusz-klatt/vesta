# UAT flow (opt-in XCUITest)

`VestaUATTests` walks the app against a **local** dev hestia and saves one
screenshot per screen, so iOS and Android can be compared side by side. It is
not part of `make test`, the `Vesta` scheme or CI. It runs only through
`make uat` / `scripts/uat.sh` (scheme `VestaUAT`).

## Prerequisites

- The local dev stack is running and seeded: `~/uat/vesta-dev/devstack.sh up`.
- For HTTPS (the default), the local TLS terminator is up: `~/uat/vesta-dev/devstack.sh tls-up`.
  It serves `https://localhost:8443` and writes its CA to `~/uat/vesta-dev/data/tls/ca.crt`.
  The script adds that CA to the simulator keychain, so the app goes through real ATS.
  Plain `http://127.0.0.1:8927` also works as a fallback (no CA needed).
- A concrete simulator UDID that no other run is using (`xcrun simctl list devices`).
  The script takes a per-device lock (`/tmp/vesta-uat-<uid>/<udid>.lock`), boots the
  simulator only if it was Shutdown, and shuts it down afterwards only if its own
  `simctl boot` succeeded. A simulator that was already booted is left running.
- Every run uninstalls Vesta and **resets that simulator's keychain** first, so step
  01 is a genuinely fresh launch. There is no opt-out (`UAT_RESET=0` is refused):
  use a simulator dedicated to UAT.
- `xcodegen` installed (`make uat` runs `make setup` first). Only one
  `xcodebuild` runs at a time on the host; the script waits for any running one.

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
| `UAT_DEVICE_UDID` | Concrete simulator UDID to run on (required; names are refused) |
| `UAT_CREDENTIALS_FILE` | `HESTIA_USER=…` / `HESTIA_PASSWORD=…` lines (required): a regular file you own, mode `0600`. Only the path is passed on |
| `UAT_OUT_DIR` | Host directory for the output (required; must not already hold `*-ios.png` or `skipped-ios.txt`) |
| `UAT_BASE_URL` | Default `https://localhost:8443`. An origin only: `https` to `localhost` or a loopback/private IP literal (`127.0.0.0/8`, `10/8`, `172.16/12`, `192.168/16`, `::1`, `fc00::/7`); plain `http` only to a loopback IP literal |
| `UAT_CA_CERT` | Optional local CA added with `xcrun simctl keychain <udid> add-root-cert` |
| `UAT_RESULT_BUNDLE` | Optional **new** path (must not exist, ends in `.xcresult`) to keep the result bundle; kept only after a clean credential scan |

The script hands values to the test runner as `TEST_RUNNER_UAT_*` variables
(xcodebuild strips the prefix). xcodebuild output is captured and printed (as a
summary) only after the credential scan below passes.

## Output

```
$UAT_OUT_DIR/
  01-server-address-ios.png
  02-what-is-hestia-ios.png
  …
  38-relaunch-persisted-ios.png
  skipped-ios.txt          # "NN-screen<TAB>reason" for every screen without a PNG
```

Each PNG is also attached to the test result (`XCTAttachment`, kept always).

Canonical screens, in iOS navigation order (Home toolbar: Review receipts,
Budget, Add receipt or Pair iPhone, Calendar, Settings):

| NN | Screen | Notes |
|---|---|---|
| 01 | server-address | Fresh launch, onboarding |
| 02 | what-is-hestia | "What is this?" sheet |
| 03 | connect-failed | Failure card, from an unreachable loopback port (`https://localhost:9`) |
| 04 | login | Empty fields; the run then relaunches and the Debug-only seam signs in |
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
| 28 | add-receipt-text | Synthetic receipt text typed in |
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

A screen the seed can't reach is skipped with a logged reason, not a failure.
The run fails only when the core path breaks: no Connect screen, a signed-in
session already present at launch, no login screen, the app can't read the
credentials file (Sign in stays disabled), sign-in doesn't reach Home, the session doesn't survive a relaunch, or
sign-out doesn't return to the login/server screen.

## Parity rule

iOS is the reference. Android captures the same screens with the same `NN-<screen>`
names (`NN-<screen>-android.png`, `skipped-android.txt`), so each pair lines up
1:1. Numbers are fixed: a skipped screen leaves a gap and nothing is renumbered.
A new screen gets the next free number on both platforms.

## Session and pairing ownership

The run owns its session and its receipt pairing. It starts from an uninstalled
app and a reset simulator keychain, signs in (which pairs this simulator for
receipts as a new device), and finally signs out. Sign-out revokes the receipt
device token of the current session, which is the device this run created, so
no pairing made outside the run is touched. The test refuses to start if a
signed-in session is already on screen at launch instead of signing it out.

## Credential rule

- Sign in only over loopback or local-CA HTTPS to a private-LAN IP literal (the
  dev stack's TLS terminator). Never through a public tunnel, a DNS name other
  than `localhost`, or a public host. The script parses `UAT_BASE_URL` and refuses
  anything else.
- Never print, log, commit or attach the credentials file or its values. Only the
  file's path is passed on: the test relaunches the app with
  `VESTA_UAT_CREDENTIALS_FILE=<path>` in its launch environment, and a seam compiled
  only into Debug builds (`Vesta/Services/UATSignInSeam.swift`, `#if DEBUG`) reads
  the file and signs in once, without putting either value into a text field. The
  test never types or reads a value, and no field holds one, so none can enter an
  XCTest activity or the accessibility snapshots XCTest logs into its diagnostics.
  Release builds (TestFlight, App Store) do not contain the seam.
- The wrapper fails closed: after the run it scans the xcodebuild console log, the
  result bundle (raw files, zstd-decompressed object store, and `xcresulttool`
  exports of the summary, tests, activities, test details, logs, attachments and
  diagnostics) and every file in `UAT_OUT_DIR` for the user name and password
  (also JSON-, HTML-, URL-escaped and UTF-16 forms). A hit fails the run with exit
  code 3, names the file but never the value, removes a leaking file from
  `UAT_OUT_DIR`, and deletes the log and bundle unseen. To find what wrote a hit,
  rerun with `UAT_SCAN_CONTEXT=1`: it prints the surrounding text with every
  credential form masked.
- The result bundle lives in a run-owned temp dir that is deleted on exit; only that
  dir is ever removed. If you keep one with `UAT_RESULT_BUNDLE`, treat it as
  sensitive and don't share it.
- Screens and docs use synthetic seed data only; use `https://hestia.example` as the
  placeholder origin anywhere outside the local run.
