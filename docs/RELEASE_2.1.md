# Vesta 2.1.x — release checklist and notes draft

This is the working checklist for Vesta `2.1.x`, the first App Store release.
`v2.1.0` (`935a825`, `#109`) is already on TestFlight with the main 2.1 features:
away-alarm presence reporting, alarm push notifications and the alarm screen,
native monthly Budget (including delegated read-only access), and receipt
review, matching, groups, and evidence. Tick each box in the PR that completes
it. Release only when every gate is ticked.

## Scope

### Merged since `v2.1.0` (`v2.1.0..origin/master`)

| Area | PR | Commit | Status |
|---|---|---|---|
| Alarm: pair again by itself when reporting is turned on | #110 | `d6c49ea` | merged |
| Alarm: presence audit fixes before turning it on (#97) | #111 | `3cdeaa5` | merged |
| Alarm: don't crash at launch when reporting is on | #113 | `5c99bcf` | merged |
| Navigation bar layout assertion stability fix on iOS 27 (#114) | #118 | `c87ac59` | merged |
| Alarm: keep Home when unpairing (#97) | #112 | `0ed9221` | merged |
| Alarm: a refresh keeps every loaded page (#102) | #116 | `f926d59` | merged |
| Alarm: clearer messages on the alarm and sign-in screens (#108) | #117 | `cce5eb7` | merged |
| UAT: scroll to Sign out, and keep labels out of the output (#115) | #119 | `daadb4d` | merged |
| Alarm: clearer Polish label for reporting when away (#91) | #120 | `faa9514` | merged |

### Still to merge before release

| Area | PR / Issue | Status |
|---|---|---|
| Alarm: turn presence reporting off without losing the device token (`DELETE /api/alarm/presence`, hestia `0.101.0`, #97) | #121 | open (draft; needs review fixes and approvals) |
| Alarm: report the place on the first launch, also offline or with an expired login (#97) | #122 | open (draft; needs reviews) |
| Alarm: keep a presence report alive in the background (#97) | #123 | open (draft; needs review fixes and approvals) |
| Alarm: allow a household member without admin rights (`alarm.view` / `alarm.control` without `system.manage_users`, hestia #499, #126) | #124 | open (draft; fixes pushed, needs re-review and phone test) |
| Alarm: adopt hestia contract `0.102.0` (`registration_id` on push alerts, plus ignore proxy 403/404 pages) and `0.103.0` ("Acknowledge all" button; approved by the owner on 14 Dec 2026, live on hestia since then) | #125 | open (not started; one PR after #123) |

Non-blocking open issues (not required for `2.1.x`): `#91` (remaining visual
iOS/Android parity items, marked `post-freeze`), `#108` (any remaining small UI
polish), and `#115` (adding an iOS 27 UAT run).

## Gates

### Code, CI and build
- [ ] #121, #122, #123, #124, and the #125 PR (`0.102.0` + `0.103.0`) are reviewed across model families and merged to `master`.
- [ ] `make test` and `make coverage` are green on `master` (`VestaTests`, `Legacy110ContractTests`, `LegacyReceipts090ContractTests`, and the 45-locale catalog completeness test).
- [ ] SonarCloud Quality Gate passes on `master` with `0` new issues.
- [ ] `PRIVACY.md` matches the shipping `2.1.x` build (presence reporting, alarm push notifications, on-device receipt OCR, device-only Keychain).
- [ ] `MARKETING_VERSION` in `project.yml` is set to the release version (`2.1.x`), and Xcode Cloud archives the release commit cleanly to TestFlight.

### Phone tests (owner and second household member)
- [ ] **Auto alarm with the whole household away and back:** with `#123` in the TestFlight build (and both household phones running it), leave home together, verify the alarm arms in Auto, return home, and verify it disarms cleanly.
- [ ] **Alerts on a locked screen:** trigger a test alert while the phone is locked, verify the generic notification arrives, and confirm tapping it opens the Alarm screen.
- [ ] **Non-admin household member sign-in:** sign in as the second household member, whose account has only `alarm.view` and `alarm.control` (no `system.manage_users`), and check that the Alarm screen, mode controls, event acknowledgements, and alarm notifications work without admin rights (needs `#124` in the TestFlight build).
- [ ] **Acknowledge all:** confirm the "Acknowledge all" button works against hestia `0.103.0` (needs `#125` in the TestFlight build).

## Review account

Apple's App Review team needs a working sign-in because Vesta connects to a
user-supplied hestia server. The initial idea was a hestia account with the
`viewer` role.

### What each app area requires and what a `viewer` sees

Checked in the app code:
`Vesta/Models/Capabilities.swift` (`Permission`, `Capabilities`, `fromLegacyRole`),
`Vesta/Services/AuthorizationWire.swift` (`MeCapabilitiesWire`),
`Vesta/Budget/BudgetAccess.swift` (`BudgetAccess.resolve`),
`Vesta/Receipts/ReceiptReviewAPI.swift` (`ReceiptReviewGate`),
`Vesta/Models/AppState.swift`,
`Vesta/Views/HomeView.swift`,
`Vesta/Views/SettingsView.swift`, and
`Vesta/Views/Alarm/AlarmView.swift`.

| App area | Hestia permission needed | Viewer sees it today? | What a reviewer would see on the production server |
|---|---|---|---|
| Home control (Rooms, Whole home, Home overview, sensors, live stream) | `ioc.view` to view; `ioc.control` to switch lights/plugs, move blinds, or set thermostats (`Capabilities.canViewIOC`, `canControlIOC`, `AppState.isReadOnly`). | **Yes (read-only).** `viewer` has `ioc.view`; all controls are disabled. | **Real rooms, real device names, live sensor/device states, and Home overview counters.** Cannot control anything. |
| A/C (Air conditioning) | `ioc.view` to show `KlimaCard`; `ioc.control` to press Set or Turn off (`HomeView.swift`). | **Yes (read-only)** if A/C is configured; controls are disabled. | **Real A/C state, mode, and temperature setpoint.** Cannot change or turn it off. |
| Calendar | `calendar.view` plus server feature `calendar_instances` (`Capabilities.canViewCalendar`, `AppState.calendarAPI`). Always read-only in Vesta. | **Only if granted** on `/api/me/capabilities` (`fromLegacyRole` includes `calendar.view` for `viewer`). | **If granted:** real household calendar events for the next 30 days (titles, times, locations). **If not granted:** button is hidden. |
| Budget (Month) | `budget.view` in `own_budget` (`can_view`) or `delegated_budget` (`can_view`), plus `budget_native_read` (and `budget_delegated_read` if delegated) and a paired device token (`BudgetAccess.resolve`, `AppState.budgetAPI`). | **No.** Hidden; no pairing prompt shown. | **Nothing today.** If granted `budget.view`, the reviewer would see **real household monthly totals, categories, and transactions**. |
| Receipts (Add receipt & Review receipts) | Add: `budget.receipts.add` + paired device token (`Capabilities.canUseReceipts`, `AppState.receiptsAPI`). Review: `budget.receipts.add`, `budget.receipts.view`, `budget.receipts.edit` on an exchanged device token (`ReceiptReviewGate`). Matching also needs `budget.receipts.match` (plus `budget.view` for group payment). | **No.** Add receipt, Review receipts, and Settings → Receipts stay hidden. | **Nothing today.** Granting receipt permissions would expose **real household receipts and transactions**, and `add`/`edit` are write permissions. |
| Alarm (Settings: presence reporting & alarm notifications) | Presence: `presence.report` + `device_exchange` (`AppState.showsPresenceSettings`). Notifications: `alarm.view` + `system.manage_users` on `master` today (`Capabilities.canViewAlarm`, `AppState.showsAlarmPushSettings`); `alarm.view` alone once `#124` merges. | **No.** Settings → Away alarm stays hidden. | **Nothing today.** `presence.report` would make the reviewer's device affect real home/away state; `alarm.view` notifications would deliver real home alarm alerts. |
| Alarm tab / screen (shield button in Home toolbar, status, events, Presence devices) | View: `alarm.view` + `system.manage_users` on `master` today; `alarm.view` alone once `#124` merges (`AppState.canViewAlarm`, `AlarmView.swift`). Change mode / acknowledge: also `alarm.control`. Presence devices list: also `system.manage_users`. | **No.** Alarm button stays hidden. | **Nothing today.** If granted `alarm.view` (after `#124`), the reviewer would see **whether the real home is armed, whether household members are home or away (with usernames), and real alarm trigger events**, though read-only. |

**Rule:** granting permissions is the owner's decision; this checklist only
proposes options. Real devices and the real alarm must never be controllable by
the review account (never grant `ioc.control`, `alarm.control`,
`presence.report`, `system.manage_users`, or any write permission on the
production server).

### Options for the owner

- **Option (a) — Production `viewer` plus a few read-only permissions.**
  Keep the account on the production server and consider adding strictly
  read-only grants so the reviewer sees more screens. None of these grants lets
  a stranger control real devices, arm or disarm the alarm, or alter household
  presence, though each exposes additional real household data the owner must
  decide whether to show:
  - `calendar.view` — read-only, no device or alarm control; safe from a
    control standpoint, **but** exposes the real household's 30-day calendar
    events (safe only if the owner is comfortable showing them or uses an empty
    calendar).
  - `alarm.view` (once `#124` is merged, without `alarm.control` or
    `system.manage_users`) — read-only alarm status and events, with no arm/disarm,
    no acknowledgements, and no Presence devices list; safe from a control
    standpoint, **but** exposes whether the real home is armed, whether
    household members are home or away, and real alarm events.
  - `budget.view` (delegated read-only, without `budget.edit` or receipts) —
    read-only monthly budget after pairing, no edits and no device/alarm
    control; **but** exposes real household spending, categories, and
    transactions.
  - Do **not** grant `ioc.control`, `alarm.control`, `presence.report`,
    `system.manage_users`, `budget.edit`, `calendar.edit`, or `budget.receipts.*`
    (receipt review requires write permissions, and `presence.report` affects
    the real home's away state).
  - *Note:* any account on the production server, `viewer` included, already
    shows real rooms, devices, and live states (`ioc.view`).

- **Option (b) — Production `viewer` with no extra permissions.**
  Grant nothing beyond the existing `viewer` role. Narrow the App Store
  "What's New" text and App Review notes so they describe only what a `viewer`
  account can actually open and check (server connection, read-only Rooms and
  A/C, display/language settings, and Calendar only if already granted).
  - *Note:* even with no extra grants, a production `viewer` still shows real
    rooms, device names, and live states (`ioc.view`), and Apple's reviewer
    cannot test Budget, Receipts, or the Alarm screen.

- **Option (c) — Separate demo hestia server with synthetic data only *(coordinator's recommendation)*.**
  Run a small, separate demo hestia container reachable by HTTPS under its own
  hostname, containing **only synthetic data**: the devstack seed, made-up
  rooms and devices, a fake gateway, and an empty or synthetic budget and
  calendar. Give it one review account with all read permissions, plus the alarm
  in a harmless demo state.
  - Reviewers can inspect every 2.1 feature, and the full "What's New" text can
    stay.
  - Zero real household data is exposed, and the demo container **must never be
    able to reach the real gateway**.
  - Cost: one small extra container. Setting up its hostname and TLS
    (Apache/Cloudflare) are the owner's actions.

- [ ] Review account option chosen by the owner (`(a)` / `(b)` / `(c)`) and verified before submission.

## App Store Connect

*Placeholders — fill in once App Store Connect has been checked.*

- [ ] **Latest TestFlight build number:** _TBD_
- [ ] **App Store version `2.1.x` created:** _TBD (yes / no)_
- [ ] **App information:** _TBD (name `Vesta`, bundle ID `ie.klatt.vesta`, subtitle, category, support/marketing URLs, privacy policy URL)_
- [ ] **Privacy nutrition label:** _TBD (verify every answer against [PRIVACY.md](../PRIVACY.md): no data collected by the developer; on-device OCR, device-only Keychain and geofence; traffic goes only to the user's own hestia server, plus APNs for opt-in alarm alerts)_
- [ ] **Screenshots:** _TBD (required iPhone display sizes; app targets iPhone only, `TARGETED_DEVICE_FAMILY: "1"`)_
- [ ] **Review notes:** _TBD (explain that Vesta connects to a user's own self-hosted hestia server; include the review server URL and credentials from **Review account** above)_
- [ ] **Export compliance:** _TBD (`ITSAppUsesNonExemptEncryption: false` is set in `project.yml`; confirm status in App Store Connect)_
- [ ] **Age rating:** _TBD_

## Owner's steps

Submitting for App Store review and releasing the app are done **by the owner
only**.

- [ ] Decide on the review account option (and set up the demo server hostname and TLS if using option (c)).
- [ ] Complete all phone tests above (and coordinate the second household member's test).
- [ ] Fill in and check every App Store Connect item above.
- [ ] **Owner only:** submit the `2.1.x` build for App Store review.
- [ ] **Owner only:** release the approved `2.1.x` build on the App Store.
- [ ] Tag `v2.1.x` on the released commit (`git tag -a v2.1.x -m "Release 2.1.x"`), push the tag, and create the GitHub Release.

## Release notes draft

*User-facing changes since 2.0.0. If option (b) is chosen for the review
account, trim the App Store "What's New" copy to the features visible to that
account.*

### English

**What's new in Vesta 2.1**

- **Away alarm.** Check whether the alarm is armed, switch between Disarmed, Auto, and Armed, review recent alarm events, and acknowledge them (including acknowledging all at once). Household members with alarm access can use the alarm without admin rights, and managers can review or remove enrolled presence devices.
- **Private presence reporting & alerts.** Optionally let your iPhone report when you are home or away using a home point saved only on your device — your coordinates never leave the iPhone. Turn on opt-in alarm push notifications to receive alerts on a locked screen.
- **Monthly budget.** View your monthly totals, spending categories, and transactions directly in Vesta, including shared read-only budgets and linked-receipt indicators.
- **Improved receipts.** Review and confirm imported receipts on your iPhone, view receipt groups, pick a matching bank transaction by hand (including foreign-currency matches), and attach a receipt as payment evidence. On-device text recognition handles curved, crumpled, and multi-photo long receipts more reliably.
- **Home & reliability fixes.** Added the Home overview card, improved Air Conditioning controls, clearer alarm and sign-in messages, localization fixes, and a navigation bar stability fix for newer iOS versions.

### Polski

**Nowości w Vesta 2.1**

- **Alarm pod nieobecność.** Sprawdzaj stan alarmu, przełączaj tryb (Rozbrojony, Auto, Uzbrojony), przeglądaj historię zdarzeń i potwierdzaj alerty (w tym wszystkie naraz). Domownicy z uprawnieniami do alarmu mogą korzystać z ekranu alarmu bez praw administratora, a osoby zarządzające mogą przeglądać i usuwać urządzenia zgłaszające obecność.
- **Prywatne zgłaszanie obecności i powiadomienia.** Opcjonalnie włącz zgłaszanie obecności na podstawie punktu domu zapisanego wyłącznie na Twoim iPhonie — współrzędne nigdy nie opuszczają urządzenia. Możesz też włączyć powiadomienia alarmu na zablokowanym ekranie.
- **Miesięczny budżet.** Przeglądaj podsumowanie miesiąca, kategorie wydatków i transakcje bezpośrednio w aplikacji, w tym udostępniony budżet w trybie tylko do odczytu oraz oznaczenia transakcji z powiązanym paragonem.
- **Ulepszone paragony.** Przeglądaj i potwierdzaj zaimportowane paragony na iPhonie, sprawdzaj grupy paragonów, ręcznie dopasowuj transakcje bankowe (także w walutach obcych) i dołączaj paragony jako dowód płatności. Rozpoznawanie tekstu na urządzeniu lepiej radzi sobie z długimi, zgiętymi i łączonymi z kilku zdjęć paragonami.
- **Ekran główny i poprawki.** Dodano kartę Stan domu, poprawiono sterowanie klimatyzacją, doprecyzowano komunikaty na ekranach alarmu i logowania, poprawiono tłumaczenia oraz usunięto problem ze stabilnością paska nawigacji w nowszych wersjach iOS.
