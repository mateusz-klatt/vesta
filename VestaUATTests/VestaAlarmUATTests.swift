import Darwin
import XCTest

/// Extended opt-in alarm UAT scenarios against the LOCAL devstack + `scripts/uat-alarm/alarm_uat.py watch`
/// + `scripts/uat-alarm/fault_proxy.py` (see docs/UAT.md, vesta #171).
///
/// Runs only when `scripts/uat.sh` is invoked with `UAT_ALARM_PLAN=main|refusals|expiry|all` and
/// `UAT_ALARM_CONTROL_DIR=<private-0700-dir>`. The default `make uat` runs `VestaUATFlowTests` only,
/// and `make test` / CI never include `VestaUATTests`.
@MainActor
final class VestaAlarmUATTests: VestaUATBaseCase {

    enum AlarmPlan: String {
        case main
        case refusals
        case expiry
        case all

        /// Every screen this plan has to reach. A missing one fails the run.
        var screens: [AlarmScreen] {
            AlarmScreen.allCases.filter { screen in
                switch screen {
                case .modeRefused, .ackRefused, .accessLost: self == .refusals || self == .all
                case .sessionExpired: self == .expiry || self == .all
                default: self == .main || self == .all
                }
            }
        }
    }

    /// Extended alarm scenario screens, numbered after canonical parity screen 42 (`42-alarm-devices`).
    enum AlarmScreen: String, CaseIterable {
        case alarmHidden = "43-alarm-hidden"
        case settingsNoAlarm = "44-settings-no-alarm"
        case settingsPresenceOnly = "45-settings-presence-only"
        case alarmReadOnly = "46-alarm-read-only"
        case alarmStatusAuto = "47-alarm-status-auto"
        case alarmEventsEmpty = "48-alarm-events-empty"
        case alarmArmConfirm = "49-alarm-arm-confirm"
        case alarmArmed = "50-alarm-armed"
        case alarmDisarmConfirm = "51-alarm-disarm-confirm"
        case alarmDisarmed = "52-alarm-disarmed"
        case alarmAutoTapped = "53-alarm-auto-tapped"
        case alarmEvents = "54-alarm-events"
        case alarmAcknowledged = "55-alarm-acknowledged"
        case alarmAckPersisted = "56-alarm-ack-persisted"
        case alarmLoadMore = "57-alarm-load-more"
        case alarmLoadedMore = "58-alarm-loaded-more"
        case alarmThirdPage = "59-alarm-third-page"
        case alarmPullRefresh = "60-alarm-pull-refresh"
        case alarmLiveEvent = "61-alarm-live-event"
        case devicesList = "62-devices-list"
        case devicesRemoveConfirm = "63-devices-remove-confirm"
        case devicesRemoved = "64-devices-removed"
        case devicesNowArmed = "65-devices-now-armed"
        case alarmAfterRemoval = "66-alarm-after-removal"
        case devicesEmpty = "67-devices-empty"
        case devicesUnsupported = "68-devices-unsupported"
        case presenceOff = "69-presence-off"
        case presencePermission = "70-presence-permission"
        case presenceOn = "71-presence-on"
        case presenceHomeSet = "72-presence-home-set"
        case notificationsToggle = "73-notifications-toggle"
        case plAlarm = "74-pl-alarm"
        case plDevices = "75-pl-devices"
        case plRemoveConfirm = "76-pl-remove-confirm"
        case plSettings = "77-pl-settings"
        case modeRefused = "78-mode-refused"
        case ackRefused = "79-ack-refused"
        case accessLost = "80-access-lost"
        case sessionExpired = "81-session-expired"
    }

    private var controlDir: URL?
    private var commands = 0
    private var captured: Set<AlarmScreen> = []
    private var skipped: [(AlarmScreen, String)] = []
    private var reportLines: [String] = []
    private var failedChecks: [String] = []

    func testAlarmUATScenarios() async throws {
        continueAfterFailure = true
        let handshake = try await prepareHarness()
        guard let planRaw = handshake.alarmPlan, let plan = AlarmPlan(rawValue: planRaw) else {
            throw UATFailure(description: "Missing or invalid alarm_plan in handshake; set UAT_ALARM_PLAN=main|refusals|expiry|all")
        }
        guard let controlPath = handshake.alarmControl, Self.isPrivateOwnedDirectory(controlPath, mode: 0o700) else {
            throw UATFailure(description: "Missing or unsafe alarm_control dir in handshake; set UAT_ALARM_CONTROL_DIR to a private 0700 directory")
        }
        controlDir = URL(fileURLWithPath: controlPath, isDirectory: true)
        defer {
            writeReport(plan: plan)
            writeSkippedList(plan: plan)
        }

        // Fail fast if `scripts/uat-alarm/uatctl.sh seed watch <dir> <udid>` is not answering.
        try hostOrThrow("summary", timeout: 10)
        try hostOrThrow("proxy off", "reset", "mode disarmed")

        app.launchEnvironment[Self.resetKey] = "1"
        app.launch()
        app.launchEnvironment.removeValue(forKey: Self.resetKey)

        try connectAndSignInFresh(baseURL: handshake.baseURL, credentialsPath: handshake.credentials)

        switch plan {
        case .main:
            alarmScenarios()
        case .refusals:
            refusals()
        case .expiry:
            try sessionExpiry(handshake: handshake)
        case .all:
            alarmScenarios()
            refusals()
            try sessionExpiry(handshake: handshake)
        }

        // Leave devstack disarmed, proxy off, and devowner absent from alarm_presence before final sign-out.
        host("proxy off", "reset", "mode disarmed")
        try verifyRelaunchPersisted()
        try performSignOut()

        for screen in plan.screens where !captured.contains(screen) {
            recordFailure("\(screen.rawValue): plan \(plan.rawValue) never reached this screen")
        }
        for failure in failedChecks {
            XCTFail(failure)
        }
    }

    override func prepareForTeardownSignOut() {
        guard controlDir != nil else { return }
        _ = sendHostCommands(["proxy off", "mode disarmed", "devices mixed"], timeout: 15, failOnError: false)
    }

    // MARK: - Initial fresh sign-in (does not overwrite canonical parity 01–07)

    private func connectAndSignInFresh(baseURL: String, credentialsPath: String) throws {
        let serverField = app.textFields["connect.serverURL"]
        let settingsButton = app.buttons["Settings"]
        try require(waitForAny([serverField, settingsButton], timeout: 30), "App did not show Connect or Home after launch")
        try require(!(settingsButton.exists && !serverField.exists),
                    "A signed-in session already exists on this simulator; refusing to run (reset it first, docs/UAT.md)")

        enterServer(baseURL)
        let userField = app.textFields["connect.username"]
        try require(userField.waitForExistence(timeout: 30),
                    "Login screen did not appear; check the dev stack, fault proxy, base URL and CA (docs/UAT.md)")
        try signInThroughSeam(baseURL: baseURL, credentialsPath: credentialsPath)
    }

    // MARK: - Host control (`scripts/uat-alarm/alarm_uat.py watch`)

    @discardableResult
    private func host(_ lines: String..., timeout: TimeInterval = 45) -> Bool {
        sendHostCommands(lines, timeout: timeout, failOnError: true)
    }

    private func hostOrThrow(_ lines: String..., timeout: TimeInterval = 45) throws {
        guard sendHostCommands(lines, timeout: timeout, failOnError: false) else {
            throw UATFailure(description: "Host watcher did not complete \(lines.joined(separator: "; ")) "
                             + "(is `scripts/uat-alarm/uatctl.sh seed watch <dir> <udid>` running?)")
        }
    }

    private func sendHostCommands(_ lines: [String], timeout: TimeInterval, failOnError: Bool) -> Bool {
        guard let dir = controlDir else {
            if failOnError { recordFailure("host \(lines): missing control dir") }
            return false
        }
        commands += 1
        let stem = "\(Int(Date().timeIntervalSince1970))-\(getpid())-\(commands)"
        let tmpPath = dir.appendingPathComponent(".\(stem).tmp").path
        let cmdPath = dir.appendingPathComponent("\(stem).cmd").path
        let donePath = dir.appendingPathComponent("\(stem).done").path
        let payload = lines.joined(separator: "\n") + "\n"

        guard writePrivateFileAtomically(payload, tmpPath: tmpPath, finalPath: cmdPath) else {
            if failOnError { recordFailure("host \(lines): could not write command file") }
            return false
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Self.isPrivateOwnedRegularFile(donePath, mode: 0o600),
               let answer = try? String(contentsOfFile: donePath, encoding: .utf8) {
                _ = unlink(donePath)
                let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != "ok" {
                    if failOnError { recordFailure("host \(lines): \(trimmed)") }
                    return false
                }
                return true
            }
            settle(0.2)
        }
        if failOnError { recordFailure("host \(lines): watcher timed out after \(Int(timeout)) s") }
        return false
    }

    private func writePrivateFileAtomically(_ content: String, tmpPath: String, finalPath: String) -> Bool {
        let fd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array(content.utf8)
        var written = 0
        var ok = true
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { ptr -> ssize_t in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: written), bytes.count - written)
            }
            if count <= 0 { ok = false; break }
            written += count
        }
        if Darwin.close(fd) != 0 { ok = false }
        guard ok, Darwin.rename(tmpPath, finalPath) == 0 else {
            _ = Darwin.unlink(tmpPath)
            return false
        }
        return true
    }

    // MARK: - Plan: main

    private func alarmScenarios() {
        // Permission gating: hidden without alarm/presence grants.
        host("grants none")
        relaunch()
        check(.alarmHidden, !app.buttons["home.alarm"].exists && !app.buttons["Alarm"].exists,
              "no alarm button on Home without grants")
        openSettings()
        scrollTo(app.buttons["Sign out"])
        check(.settingsNoAlarm, !app.staticTexts["Away alarm"].exists && !app.switches["Alarm notifications"].exists,
              "no Away alarm section without grants")
        closeSheet()

        host("grants presence")
        relaunch()
        openSettings()
        let presenceToggle = app.switches["Report when I’m away"]
        let offered = scrollTo(presenceToggle)
        check(.settingsPresenceOnly, offered && !app.switches["Alarm notifications"].exists,
              "presence toggle only with presence.report grant")
        closeSheet()

        host("grants view")
        relaunch()
        if openAlarm() {
            check(.alarmReadOnly,
                  app.staticTexts["You can view the alarm but not change it."].exists
                      && !app.buttons["alarm.devices"].exists
                      && !app.segmentedControls.buttons["Armed"].isEnabled,
                  "read-only: note shown, mode disabled, no Presence devices row")
            closeSheet()
        }

        // Status and modes.
        host("grants full", "mode auto", "devices mixed", "events empty", "sensors")
        relaunch()
        guard openAlarm() else { return }
        func alarmOpen() -> Bool { app.navigationBars["Alarm"].exists }

        check(.alarmStatusAuto, app.segmentedControls.buttons["Automatic"].isSelected, "Automatic selected")
        check(.alarmEventsEmpty,
              app.staticTexts["No alarm events"].exists || scrollTo(app.staticTexts["No alarm events"]),
              "empty event list")
        scrollToTopOfSheet()

        setAlarmMode("Armed", confirm: "Arm", shot: .alarmArmConfirm)
        check(.alarmArmed,
              alarmOpen()
                  && app.staticTexts["The alarm is armed"].waitForExistence(timeout: 10)
                  && app.segmentedControls.buttons["Armed"].isSelected,
              "tapped Arm: armed and screen stays open")

        setAlarmMode("Disarmed", confirm: "Disarm", shot: .alarmDisarmConfirm)
        check(.alarmDisarmed,
              alarmOpen()
                  && app.staticTexts["The alarm is not armed"].waitForExistence(timeout: 10)
                  && app.segmentedControls.buttons["Disarmed"].isSelected,
              "tapped Disarm: disarmed and screen stays open")

        setAlarmMode("Automatic", confirm: nil, shot: nil)
        check(.alarmAutoTapped,
              alarmOpen() && app.segmentedControls.buttons["Automatic"].isSelected,
              "tapped Automatic from disarmed")

        // Events: pending, fired, acknowledged, cancelled; single acknowledge + persistence across relaunch.
        host("mode armed", "events many")
        pull()
        let acknowledge = app.buttons.matching(identifier: "Acknowledge")
        let firstCancelled = app.staticTexts["Cancelled"].firstMatch
        scrollTo(firstCancelled)
        check(.alarmEvents,
              acknowledge.count >= 2
                  && app.staticTexts["Pending"].firstMatch.exists
                  && firstCancelled.exists,
              "pending, fired, acknowledged and cancelled rows (\(acknowledge.count) unacked)")
        let unackedBefore = acknowledge.count
        if unackedBefore > 0 {
            acknowledge.firstMatch.tap()
            settle(3)
        }
        check(.alarmAcknowledged,
              unackedBefore >= 1 && alarmOpen() && acknowledge.count == unackedBefore - 1,
              "fired event acknowledged (\(unackedBefore) -> \(acknowledge.count))")

        relaunch()
        if openAlarm() {
            scrollTo(firstCancelled)
            check(.alarmAckPersisted,
                  unackedBefore >= 1 && acknowledge.count == unackedBefore - 1,
                  "acknowledgement persisted after relaunch (\(acknowledge.count) unacked)")

            // Pagination across 130 seeded rows (3 pages of 50).
            let more = app.buttons["Load more"]
            let foundFirst = fling(to: more)
            check(.alarmLoadMore, foundFirst, "Load more after the first 50 rows")
            if foundFirst {
                more.tap()
                waitForSpinners()
                settle(3)
                // A page that failed to load leaves the button where it was. 50 new rows push it off the screen.
                check(.alarmLoadedMore, alarmOpen() && !more.isHittable, "second page appended")
                let foundSecond = fling(to: more)
                if foundSecond {
                    more.tap()
                    waitForSpinners()
                    settle(3)
                }
                check(.alarmThirdPage, foundSecond && !fling(to: more, limit: 20),
                      "Load more disappears after loading all 130 rows")
            }
            closeSheet()
        }

        // Pull-to-refresh for a silently added event, then live 0x7e door-open event without touching the screen.
        if openAlarm() {
            scrollTo(firstCancelled)
            let beforePull = acknowledge.count
            host("events add")
            scrollToTopOfSheet()
            pull()
            scrollTo(firstCancelled)
            check(.alarmPullRefresh, acknowledge.count > beforePull,
                  "pull-to-refresh shows a new event (\(beforePull) -> \(acknowledge.count))")

            let beforeLive = acknowledge.count
            let start = Date()
            host("fire")
            while acknowledge.count <= beforeLive && Date().timeIntervalSince(start) < 25 {
                settle(0.5)
            }
            check(.alarmLiveEvent, acknowledge.count > beforeLive,
                  "live event appeared after \(Int(Date().timeIntervalSince(start))) s")
            closeSheet()
        }

        presenceDevices()
        presenceAndNotifications()
        polish()
        host("reset", "mode disarmed")
    }

    private func presenceDevices() {
        host("mode auto", "devices mixed")
        relaunch()
        if openDevices() {
            check(.devicesList,
                  app.staticTexts["Example iPhone"].exists && app.staticTexts["Silent"].exists,
                  "devices list shows enrolled and silent devices")
            let remove = app.buttons.matching(identifier: "Remove")
            let before = remove.count
            remove.firstMatch.tap()
            settle(1)
            check(.devicesRemoveConfirm, app.staticTexts["Remove this device?"].exists,
                  "removal confirmation alert shown")
            confirmRemoval("Remove")
            check(.devicesRemoved, remove.count == max(0, before - 1),
                  "one device removed (\(before) -> \(remove.count))")
            goBack()
            closeSheet()
        }

        host("devices arm")
        relaunch()
        if openDevices() {
            let homeRowRemove = app.cells.containing(.staticText, identifier: "Example iPhone")
                .buttons["Remove"].firstMatch
            let removeButton = homeRowRemove.waitForExistence(timeout: 5)
                ? homeRowRemove
                : app.buttons["Remove"].firstMatch
            removeButton.tap()
            settle(1)
            confirmRemoval("Remove")
            let armedBanner = app.staticTexts["The alarm is now armed."]
            check(.devicesNowArmed,
                  armedBanner.waitForExistence(timeout: 10) || marker("alarm.devices.armed").exists,
                  "now-armed banner shown after removing last device at home")
            goBack()
            settle(2)
            check(.alarmAfterRemoval,
                  app.staticTexts["The alarm is armed"].waitForExistence(timeout: 10),
                  "alarm screen shows armed after last-home device removal")
            closeSheet()
        }

        host("devices empty")
        relaunch()
        if openDevices() {
            check(.devicesEmpty,
                  app.staticTexts["No devices report presence yet."].waitForExistence(timeout: 10),
                  "empty presence devices list")
            goBack()
            closeSheet()
        }

        host("devices mixed", "proxy devices-404")
        relaunch()
        if openDevices() {
            check(.devicesUnsupported,
                  app.staticTexts["Your server doesn’t support this yet."].waitForExistence(timeout: 10),
                  "unsupported server notice on 404")
            goBack()
            closeSheet()
        }
        host("proxy off")
    }

    private func presenceAndNotifications() {
        host("location")
        relaunch()
        openSettings()
        let toggle = app.switches["Report when I’m away"]
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        scrollTo(toggle)
        check(.presenceOff, toggle.exists && (toggle.value as? String) == "0", "presence toggle initially off")

        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        let prompt = springboard.alerts.firstMatch.waitForExistence(timeout: 6)
        check(.presencePermission, prompt, "location permission prompt shown")
        for label in ["Allow While Using App", "Change to Always Allow"] {
            let button = springboard.buttons[label]
            if button.waitForExistence(timeout: 5) {
                button.tap()
                settle(2)
            }
        }
        scrollTo(app.buttons["Sign out"])
        check(.presenceOn, (toggle.value as? String) == "1", "presence toggle enabled")

        let setHome = app.buttons["Set home here"]
        if scrollTo(setHome) {
            setHome.tap()
            settle(5)
        }
        let always = springboard.buttons["Change to Always Allow"]
        if always.exists {
            always.tap()
            settle(2)
        }
        check(.presenceHomeSet, app.staticTexts["Home is set"].waitForExistence(timeout: 10), "home geofence saved")

        let notify = app.switches["Alarm notifications"]
        if scrollTo(notify) {
            notify.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            let allow = springboard.buttons["Allow"]
            if allow.waitForExistence(timeout: 6) { allow.tap() }
            settle(4)
        }
        check(.notificationsToggle, notify.exists,
              "notifications toggle visible (value=\(notify.value as? String ?? "?"))")

        // Turn both toggles back off and clear devowner from alarm_presence so later Alarm views never render the login.
        if notify.exists, (notify.value as? String) == "1" {
            notify.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            settle(2)
        }
        if scrollTo(toggle), (toggle.value as? String) == "1" {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            settle(3)
        }
        closeSheet()
        host("devices mixed")
    }

    private func polish() {
        host("mode armed", "devices mixed", "events many")
        relaunch(language: "pl")
        let alarm = app.buttons["home.alarm"]
        if alarm.waitForExistence(timeout: 8) {
            alarm.tap()
            _ = app.segmentedControls.firstMatch.waitForExistence(timeout: 15)
            waitForSpinners()
            settle(2)
            check(.plAlarm,
                  app.navigationBars["Alarm"].exists && app.staticTexts["Alarm jest uzbrojony"].exists,
                  "Polish alarm screen")
            let row = app.buttons["alarm.devices"].firstMatch
            if scrollTo(row) {
                row.tap()
                waitForSpinners()
                settle(3)
                check(.plDevices, app.navigationBars["Urządzenia zgłaszające obecność"].exists,
                      "Polish presence devices screen")
                let remove = app.buttons["Usuń"].firstMatch
                if remove.waitForExistence(timeout: 5) {
                    remove.tap()
                    settle(1.5)
                    check(.plRemoveConfirm, app.staticTexts["Usunąć to urządzenie?"].exists,
                          "Polish device removal confirmation")
                    let cancel = app.alerts.buttons["Anuluj"].firstMatch
                    if cancel.exists { cancel.tap(); settle(1) }
                }
            }
        }
        relaunch(language: "pl")
        app.buttons["Ustawienia"].firstMatch.tap()
        settle(2)
        scrollTo(app.buttons["Wyloguj"], maxSwipes: 6)
        check(.plSettings, app.buttons["Wyloguj"].exists, "Polish settings screen")
        relaunch(language: "en")
    }

    // MARK: - Plan: refusals

    private func refusals() {
        let refused = app.staticTexts["The server refused the change."]
        func alarmOpen() -> Bool { app.navigationBars["Alarm"].exists }

        host("reset", "mode auto", "proxy write-403")
        relaunch()
        if openAlarm() {
            setAlarmMode("Armed", confirm: "Arm", shot: nil)
            check(.modeRefused,
                  alarmOpen()
                      && refused.waitForExistence(timeout: 5)
                      && app.segmentedControls.buttons["Automatic"].isSelected,
                  "refused mode change keeps screen open and restores Automatic")
            settle(6)
            recordCheck("mode-refused-later", alarmOpen() && refused.exists,
                        "refused notice still shown 6 s later")
            closeSheet()
        }

        // After a relaunch, the notice can only come from the refused acknowledgement.
        relaunch()
        if openAlarm() {
            let noticeBefore = refused.exists
            let acknowledge = app.buttons.matching(identifier: "Acknowledge")
            scrollTo(acknowledge.firstMatch)
            let before = acknowledge.count
            if before > 0 { acknowledge.firstMatch.tap() }
            let noticeAfter = refused.waitForExistence(timeout: 10)
            settle(2)
            let after = acknowledge.count
            check(.ackRefused, alarmOpen() && !noticeBefore && noticeAfter && before > 0 && after == before,
                  "refused acknowledge shows the notice, keeps screen open and count unchanged (\(before) -> \(after))")
            closeSheet()
        }

        // Live grant withdrawal while the Arm confirmation alert is open.
        host("proxy off", "grants full", "mode auto")
        relaunch()
        if openAlarm() {
            app.segmentedControls.buttons["Armed"].tap()
            let armButton = app.alerts.buttons["Arm"].firstMatch.exists
                ? app.alerts.buttons["Arm"].firstMatch
                : app.buttons["Arm"].firstMatch
            if armButton.waitForExistence(timeout: 5) {
                host("grants view")
                armButton.tap()
                settle(5)
            }
            check(.accessLost,
                  alarmOpen()
                      && refused.exists
                      && !app.segmentedControls.buttons["Armed"].isEnabled,
                  "withdrawn alarm.control shows refusal and disables mode picker")
            closeSheet()
        }

        host("proxy off", "reset", "mode disarmed")
    }

    // MARK: - Plan: expiry

    private func sessionExpiry(handshake: Handshake) throws {
        host("reset", "mode armed")
        relaunch()
        if openAlarm() {
            host("proxy revoke-next")
            pull()
            settle(3)
            let login = app.textFields["connect.username"]
            check(.sessionExpired, login.waitForExistence(timeout: 15),
                  "server-side 401 session revocation returns to sign-in")
            // Sign in again via the handshake seam so the run finishes with normal explicit sign-out.
            try signInThroughSeam(baseURL: handshake.baseURL, credentialsPath: handshake.credentials)
        }
        host("proxy off", "reset", "mode disarmed")
    }

    // MARK: - Alarm UI helpers

    private func relaunch(language: String = "en") {
        app.terminate()
        app.launchEnvironment.removeValue(forKey: Self.credentialsFileKey)
        app.launchEnvironment.removeValue(forKey: Self.originKey)
        app.launchArguments = ["-AppleLanguages", "(\(language))",
                               "-AppleLocale", language == "pl" ? "pl_PL" : "en_US"]
        app.launch()
        _ = app.buttons[language == "pl" ? "Ustawienia" : "Settings"].waitForExistence(timeout: 30)
        if language == "en" { dismissInterruptions() }
        waitForSpinners()
        settle(2)
    }

    private func openAlarm() -> Bool {
        let button = app.buttons["home.alarm"]
        if button.waitForExistence(timeout: 8), button.isHittable {
            button.tap()
        } else if let item = toolbarButton("Alarm") {
            item.tap()
        } else {
            recordFailure("openAlarm: no alarm button; visible: \(visibleSummary())")
            return false
        }
        let shown = app.navigationBars["Alarm"].waitForExistence(timeout: 15)
        waitForSpinners()
        settle()
        if !shown { recordFailure("openAlarm: alarm screen did not open; visible: \(visibleSummary())") }
        return shown
    }

    private func openSettings() {
        toolbarButton("Settings")?.tap()
        if !app.navigationBars["Settings"].waitForExistence(timeout: 10) {
            recordFailure("openSettings: Settings did not open; visible: \(visibleSummary())")
        }
        settle()
    }

    private func openDevices() -> Bool {
        guard openAlarm() else { return false }
        let row = app.buttons["alarm.devices"].firstMatch
        guard scrollTo(row) else {
            recordFailure("openDevices: no Presence devices row; visible: \(visibleSummary())")
            return false
        }
        row.tap()
        waitForSpinners()
        settle(2)
        return true
    }

    private func setAlarmMode(_ segment: String, confirm: String?, shot: AlarmScreen?) {
        app.segmentedControls.buttons[segment].tap()
        guard let confirm else {
            settle(2)
            return
        }
        let alertButton = app.alerts.buttons[confirm].firstMatch
        let fallbackButton = app.buttons[confirm].firstMatch
        let shown = alertButton.waitForExistence(timeout: 5) || fallbackButton.waitForExistence(timeout: 2)
        let target = alertButton.exists ? alertButton : fallbackButton
        settle(1)
        if let shot { check(shot, shown, "confirmation alert offers \(confirm)") }
        if shown { target.tap() }
        settle(2)
    }

    private func confirmRemoval(_ title: String) {
        let alertButton = app.alerts.buttons[title].firstMatch
        if alertButton.waitForExistence(timeout: 5) {
            alertButton.tap()
            settle(3)
            return
        }
        let buttons = app.buttons.matching(identifier: title)
        buttons.element(boundBy: max(0, buttons.count - 1)).tap()
        settle(3)
    }

    private func pull() {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        top.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)))
        settle(3)
        waitForSpinners()
    }

    private func fling(to element: XCUIElement, limit: Int = 30) -> Bool {
        for _ in 0..<limit {
            if element.exists && element.isHittable { return true }
            app.swipeUp(velocity: .fast)
        }
        return element.exists && element.isHittable
    }

    private func scrollToTopOfSheet() {
        for _ in 0..<8 where !app.segmentedControls.buttons["Armed"].isHittable {
            app.swipeDown(velocity: .fast)
        }
        settle(1)
    }

    // MARK: - Reporting & screenshots

    private func check(_ screen: AlarmScreen, _ ok: Bool, _ what: String) {
        recordCheck(screen.rawValue, ok, what)
        saveScreenshot(named: screen.rawValue)
        captured.insert(screen)
    }

    private func recordCheck(_ name: String, _ ok: Bool, _ what: String) {
        let detail = ok ? what : "\(what); visible: \(visibleSummary())"
        let line = "CHECK \(name) \(ok ? "PASS" : "FAIL") \(detail)"
        reportLines.append(line)
        log(line)
        if !ok { failedChecks.append(line) }
    }

    private func recordFailure(_ message: String) {
        let line = "ERROR \(message)"
        reportLines.append(line)
        failedChecks.append(line)
        log(line)
    }

    private func writeReport(plan: AlarmPlan) {
        var lines = ["# alarm-uat plan=\(plan.rawValue)"]
        lines.append(contentsOf: reportLines)
        let text = lines.joined(separator: "\n") + "\n"
        let file = outDir.appendingPathComponent("alarm-report-ios.txt")
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            XCTFail("Could not write alarm-report-ios.txt: \(error.localizedDescription)")
        }
    }

    private func writeSkippedList(plan: AlarmPlan) {
        for screen in AlarmScreen.allCases where !captured.contains(screen) {
            skipped.append((screen, plan.screens.contains(screen)
                ? "Missed in plan \(plan.rawValue)" : "Not part of plan \(plan.rawValue)"))
        }
        let ordered = skipped.sorted { $0.0.rawValue < $1.0.rawValue }
        let text = ordered.map { "\($0.0.rawValue)\t\($0.1)\n" }.joined()
        let file = outDir.appendingPathComponent("skipped-ios.txt")
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            XCTFail("Could not write skipped-ios.txt: \(error.localizedDescription)")
        }
    }
}
