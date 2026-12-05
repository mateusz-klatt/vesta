# UAT flow (opt-in XCUITest)

`VestaUATTests` walks the app against a **local** dev hestia and saves one
screenshot per screen, so iOS and Android can be compared side by side. It is
not part of `make test`, the `Vesta` scheme or CI. It runs only through
`make uat` / `scripts/uat.sh` (scheme `VestaUAT`, build configuration `UAT`).

The `UAT` configuration is a Debug-type configuration that adds the `VESTA_UAT`
compilation condition. Only it compiles in the app's UAT seams
(`Vesta/Services/UATSeam.swift`: the sign-in hook in `ConnectView` and the
receipt-text fixture in `ReceiptScanView`). Debug and Release builds don't contain
them; only the seams' side-effect-free checks are in every build, for unit tests.

## Prerequisites

- The local dev stack is running and seeded: `~/uat/vesta-dev/devstack.sh up`
  (`seed` creates the synthetic fixture account and writes its credentials file).
- For HTTPS (the default), the local TLS terminator is up: `~/uat/vesta-dev/devstack.sh tls-up`.
  It serves `https://localhost:8443` and writes its CA to `~/uat/vesta-dev/data/tls/ca.crt`.
  The script adds that CA to the simulator keychain, so the app goes through real ATS.
  Plain `http://127.0.0.1:8927` also works as a fallback (no CA needed).
- A dedicated, **Shutdown** simulator, given by its concrete UDID (`xcrun simctl list devices`).
  The script takes a per-device lock (`/tmp/vesta-uat-<uid>/<udid>.lock`), **erases** the
  simulator, boots it, and on exit (failed run or not) shuts it down and erases it again.
  A booted simulator is refused, and there is no opt-out (`UAT_RESET=0` is refused).
- `zstd` installed (the credential scan needs it), and `xcodegen` (`make uat` runs
  `make setup` first). Only one `xcodebuild` runs at a time on the host; the script
  waits for any running one.
- If the devstack's receipt-device slots are full, Review receipts disappears from
  Home. Revoke the devstack's stale device tokens first (devstack database only;
  see the devstack notes).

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
| `UAT_BASE_URL` | Default `https://localhost:8443`. A loopback origin only: `https` to `localhost`, `127.0.0.0/8` or `::1`; plain `http` only to a loopback IP literal |
| `UAT_CA_CERT` | The devstack CA; required for `https`. The pre-flight probe trusts only it, and it is added to the simulator keychain |
| `UAT_RESULT_BUNDLE` | Optional **new** path (must not exist, ends in `.xcresult`) to keep the result bundle; kept only after a clean credential scan |
| `UAT_SCAN_CONTEXT` | `1` prints the masked surroundings of a credential-scan hit (debugging) |

xcodebuild runs under `env -i` with an allowlist (`PATH`, `HOME`, `TMPDIR`, `USER`,
`LOGNAME`, `LANG`, `DEVELOPER_DIR` and the three `TEST_RUNNER_UAT_*` values it needs;
xcodebuild hands those to the runner without the prefix), so nothing else the caller
exported reaches the build or the runner. Its output is captured and printed (as a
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

A screen the seed can't reach is skipped with a logged reason, not a failure.
The run fails only when the core path breaks: a non-loopback `UAT_BASE_URL` or no
hestia answering there, no Connect screen, a signed-in session already present at
launch, no login screen, sign-in doesn't reach Home (unreadable credentials file,
or not the fixture account), the session doesn't survive a relaunch, or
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
server. The wrapper then erases the simulator whatever happened. Only if the
runner itself dies (killed or crashed) before teardown can a devstack token
outlive the run; it belongs to the synthetic fixture account on the local
devstack and is cleared by revoking the devstack's stale device tokens.

## Credential rule

- Sign in only to the local devstack over loopback (`localhost`, `127.0.0.0/8`,
  `::1`). Never through a tunnel, a LAN host or a public host. This is checked in
  three places, so running the scheme directly (Xcode, plain `xcodebuild`) refuses
  on its own:
  1. `scripts/uat.sh` parses `UAT_BASE_URL` structurally, and requires the devstack
     CA for https. Before the run it probes `/api/auth/features` trusting only that CA,
     and checks that the credentials file holds the synthetic fixture account (by
     SHA-256 of the user name, the one `seed_budget.py` seeds; the name never prints).
  2. Before handing the app anything, the test requires a loopback `UAT_BASE_URL` and
     repeats the features probe from inside the simulator. An https devstack answers
     only if its CA is in that simulator's keychain.
  3. The app seam signs in only if the app's active origin is loopback and equals the
     origin the test named, and only if the file's user is the fixture account (same
     digest). Otherwise it does nothing.
- Never print, log, commit or attach the credentials file or its values. The script
  snapshots the file once into its private temp dir (mode `0600`, deleted on exit) and
  uses that snapshot for both the sign-in and the scan. Only the snapshot's path is
  passed on. The test relaunches the app with `VESTA_UAT_CREDENTIALS_FILE=<path>` and
  `VESTA_UAT_ORIGIN=<origin>` in its launch environment, and the seam signs in once
  without putting either value into a text field. The test never types or reads a
  value, and no field holds one, so none can enter an XCTest activity or the
  accessibility snapshots XCTest logs into its diagnostics.
- The receipt text for 28/29 is synthetic and comes from the launch environment
  (`VESTA_UAT_RECEIPT_TEXT`). In the UAT configuration "Paste text" uses it instead
  of the pasteboard, so the host or simulator pasteboard is never read.
- The wrapper fails closed. After the run it scans the xcodebuild console log, the
  result bundle and the staged output for the user name and password (also JSON-,
  HTML-, URL-escaped and UTF-16 forms). The bundle is scanned raw, with every zstd
  frame of its object store decompressed, and through `xcresulttool` exports of the
  summary, tests, activities and test details per test, every log the bundle
  advertises, attachments and diagnostics. A hit fails the run with exit code 3 and
  names the file but never the value. So does a missing bundle, a failed export,
  decompression or parse, or an unreadable file. To find what wrote a hit, rerun
  with `UAT_SCAN_CONTEXT=1`, which prints the surrounding text with every credential
  form masked.
- Screenshots and the skip report are written to a private staging dir and moved to
  `UAT_OUT_DIR` only after a clean scan. A failed scan publishes nothing.
- The result bundle, log, staging dir and snapshot live in a run-owned temp dir that is
  deleted on exit; only that dir is ever removed. If you keep a bundle with
  `UAT_RESULT_BUNDLE`, treat it as sensitive and don't share it.
- Screens and docs use synthetic seed data only; use `https://hestia.example` as the
  placeholder origin anywhere outside the local run.
