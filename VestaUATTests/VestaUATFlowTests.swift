import XCTest

/// Opt-in UAT walkthrough against a LOCAL dev hestia (see docs/UAT.md).
///
/// Run only through `scripts/uat.sh` / `make uat`; the Vesta scheme (and so
/// `make test` and CI) never includes this target. Every captured step writes
/// `NN-<screen>-ios.png` to the wrapper's staging dir (published to `UAT_OUT_DIR` after its scan) and attaches the same image to the
/// result. A screen the seed can't reach (or that needs a camera, a second
/// account, a forced error or a data write) is skipped with a logged reason and
/// listed in `skipped-ios.txt` next to them. Android mirrors the NN names.
@MainActor
final class VestaUATFlowTests: VestaUATBaseCase {

    /// Canonical parity catalogue (iOS navigation order). The number belongs to
    /// the screen, so a skip leaves a gap rather than renumbering the rest.
    enum Screen: String, CaseIterable {
        case serverAddress = "01-server-address"
        case whatIsHestia = "02-what-is-hestia"
        case connectFailed = "03-connect-failed"
        case login = "04-login"
        case loginQRScanner = "05-login-qr-scanner"
        case loginQRConfirm = "06-login-qr-confirm"
        case home = "07-home"
        case homeAC = "08-home-ac"
        case homeWholeHome = "09-home-whole-home"
        case homeRooms = "10-home-rooms"
        case homeViewer = "11-home-viewer"
        case receiptsReview = "12-receipts-review"
        case receiptsReviewDetail = "13-receipts-review-detail"
        case receiptsTransactionPicker = "14-receipts-transaction-picker"
        case receiptsEvidenceConfirm = "15-receipts-evidence-confirm"
        case receiptsGroup = "16-receipts-group"
        case receiptsGroupsList = "17-receipts-groups-list"
        case budget = "18-budget"
        case budgetCurrencyMenu = "19-budget-currency-menu"
        case budgetAnalytics = "20-budget-analytics"
        case budgetTransactions = "21-budget-transactions"
        case budgetCategory = "22-budget-category"
        case budgetError = "23-budget-error"
        case pairDevice = "24-pair-device"
        case pairQRScanner = "25-pair-qr-scanner"
        case addReceipt = "26-add-receipt"
        case addReceiptLong = "27-add-receipt-long"
        case addReceiptText = "28-add-receipt-text"
        case addReceiptReview = "29-add-receipt-review"
        case addReceiptSaved = "30-add-receipt-saved"
        case calendar = "31-calendar"
        case calendarGroupMenu = "32-calendar-group-menu"
        case calendarEmpty = "33-calendar-empty"
        case settings = "34-settings"
        case settingsLanguage = "35-settings-language"
        case settingsUnpair = "36-settings-unpair"
        case signedOut = "37-signed-out"
        case relaunchPersisted = "38-relaunch-persisted"
        case alarm = "39-alarm"
        case alarmArmConfirm = "40-alarm-arm-confirm"
        case alarmArmed = "41-alarm-armed"
        case alarmDevices = "42-alarm-devices"
    }

    /// Synthetic receipt text for 28/29 (no real merchant, NIP or card data).
    private static let syntheticReceipt = """
        EXAMPLE MARKET
        NIP 0000000000
        2026-12-01 12:00
        PARAGON FISKALNY
        CHLEB 1 x 4,50 4,50
        MLEKO 2 x 3,20 6,40
        SUMA PLN 10,90
        KARTA 10,90
        """

    private var skipped: [(Screen, String)] = []
    private var captured: Set<Screen> = []

    func testUATFlow() async throws {
        try await runFlow()
    }

    private func runFlow() async throws {
        // Handshake first, before anything is written or launched: only scripts/uat.sh can start a
        // run. It creates a one-time token, passes it in the environment, and writes it with every
        // path this run may use into a 0600 handshake file in its private temp dir. A direct scheme
        // run (Xcode, plain xcodebuild) has neither and stops here.
        let handshake = try await prepareHarness(receiptText: Self.syntheticReceipt)
        defer { writeSkippedList() }

        // First launch only: the app clears any saved session and origin before starting.
        app.launchEnvironment[Self.resetKey] = "1"
        app.launch()
        app.launchEnvironment.removeValue(forKey: Self.resetKey)

        try connectAndSignIn(baseURL: handshake.baseURL, credentialsPath: handshake.credentials)
        homeSections()
        receiptReview()
        returnHome()
        budget()
        pairing()
        returnHome()
        addReceipt()
        returnHome()
        calendar()
        returnHome()
        alarm()
        returnHome()
        settings()
        try relaunchPersisted()
        try signOut()
    }

    // MARK: - 01–07 Connect, sign in, Home

    private func connectAndSignIn(baseURL: String, credentialsPath: String) throws {
        let serverField = app.textFields["connect.serverURL"]
        let settingsButton = app.buttons["Settings"]
        try require(waitForAny([serverField, settingsButton], timeout: 30), "App did not show Connect or Home after launch")
        // The run owns its session and pairing: signing out a pre-existing session could revoke
        // a pairing this run did not create, so refuse instead (scripts/uat.sh always resets first).
        try require(!(settingsButton.exists && !serverField.exists),
                    "A signed-in session already exists on this simulator; refusing to run (reset it first, docs/UAT.md)")

        settle()
        capture(.serverAddress)

        let whatIsThis = app.buttons["What is this?"]
        if whatIsThis.exists {
            whatIsThis.tap()
            if app.staticTexts["What is hestia?"].waitForExistence(timeout: 5) {
                settle()
                capture(.whatIsHestia)
            } else {
                skip(.whatIsHestia, "What is hestia? sheet did not open")
            }
            closeSheet(button: "Done")
        } else {
            skip(.whatIsHestia, "No onboarding card (a server was already saved)")
        }

        enterServer(Self.unreachableOrigin)
        if app.buttons["Try again"].waitForExistence(timeout: 20) {
            settle()
            capture(.connectFailed)
        } else {
            skip(.connectFailed, "Unreachable loopback origin did not produce the failure card")
        }

        enterServer(baseURL)
        let userField = app.textFields["connect.username"]
        if !userField.waitForExistence(timeout: 30) {
            throw UATFailure(description: "Login screen did not appear; check the dev stack, base URL and CA (docs/UAT.md)")
        }
        settle()
        // Both fields are empty (and stay empty: the seam below never fills them).
        capture(.login)
        skip(.loginQRScanner, "Needs a camera")
        skip(.loginQRConfirm, "Needs a scanned sign-in QR code (camera)")

        // Relaunch with the credentials file's path: the UAT-configuration seam
        // (Vesta/Services/UATSeam.swift) reads it and signs in once, so no value is
        // typed here or shown in a field (element values are logged in test diagnostics).
        try signInThroughSeam(baseURL: baseURL, credentialsPath: credentialsPath)
        capture(.home)
    }

    // MARK: - 08–11 Home sections

    private func homeSections() {
        if scrollTo(app.staticTexts["Air conditioning"]) {
            settle()
            capture(.homeAC)
        } else {
            skip(.homeAC, "No A/C card on Home (klima not configured or not visible to this account)")
        }
        if scrollTo(app.staticTexts["Whole home"]) {
            settle()
            capture(.homeWholeHome)
        } else {
            skip(.homeWholeHome, "No Whole home card (no lights or blinds)")
        }
        if scrollTo(app.staticTexts["home.roomName"].firstMatch) {
            app.swipeUp(velocity: .slow)
            settle()
            capture(.homeRooms)
        } else {
            skip(.homeRooms, "No room cards on Home")
        }
        skip(.homeViewer, "Needs a second (viewer) account")
        scrollToTop()
    }

    // MARK: - 12–17 Receipt review

    private func receiptReview() {
        let screens: [Screen] = [.receiptsReview, .receiptsReviewDetail, .receiptsTransactionPicker,
                                 .receiptsEvidenceConfirm, .receiptsGroup, .receiptsGroupsList]
        guard let open = toolbarButton("Review receipts") else {
            screens.forEach { skip($0, "No Review receipts button (receipt review unavailable for this account)") }
            return
        }
        open.tap()
        guard app.navigationBars["Receipts"].waitForExistence(timeout: 15) else {
            screens.forEach { skip($0, "Receipts sheet did not open") }
            closeSheet()
            return
        }
        let row = app.buttons["receipts.row"].firstMatch
        let detailScreens: [Screen] = [.receiptsReviewDetail, .receiptsTransactionPicker, .receiptsEvidenceConfirm, .receiptsGroup]
        if waitForAny([row, app.staticTexts["No receipts to review"]], timeout: 20) {
            waitForSpinners()
            settle()
            capture(.receiptsReview)
        } else {
            skip(.receiptsReview, "Receipts list did not load; visible: \(visibleSummary())")
        }

        if row.exists && waitForEnabled(row) {
            // The detail's title is the shop name, so its List identifier is the destination marker.
            if drillDown(row, expecting: marker("receipts.detail")) {
                waitForSpinners()
                settle()
                capture(.receiptsReviewDetail)
                receiptDetailExtras()
                goBack()
            } else {
                let visible = visibleSummary()
                detailScreens.forEach { skip($0, "Receipt detail did not open; visible: \(visible)") }
            }
        } else {
            detailScreens.forEach { skip($0, "No receipt to open in the review list") }
        }

        let groups = app.buttons["Receipt groups"]
        if groups.waitForExistence(timeout: 5), waitForEnabled(groups) {
            groups.tap()
            if app.navigationBars["Receipt groups"].waitForExistence(timeout: 10) {
                waitForSpinners()
                settle()
                capture(.receiptsGroupsList)
            } else {
                skip(.receiptsGroupsList, "Receipt groups page did not open")
            }
            goBack()
        } else {
            skip(.receiptsGroupsList, "No Receipt groups entry (group discovery unavailable)")
        }
        closeSheet()
    }

    /// 14–16 from an open receipt detail; nothing here is confirmed or saved.
    private func receiptDetailExtras() {
        let find = app.buttons["Find another transaction…"]
        if scrollTo(find), waitForEnabled(find) {
            find.tap()
            if app.navigationBars["Bank transaction"].waitForExistence(timeout: 10) {
                waitForSpinners()
                settle()
                capture(.receiptsTransactionPicker)
            } else {
                skip(.receiptsTransactionPicker, "Transaction picker did not open")
            }
            closeSheet(button: "Cancel")
        } else {
            skip(.receiptsTransactionPicker, "No Find another transaction… action on this receipt")
        }

        let attach = app.buttons["Attach as evidence"]
        if scrollTo(attach), waitForEnabled(attach) {
            attach.tap()
            let alert = app.alerts.firstMatch
            if alert.waitForExistence(timeout: 5) {
                settle(0.8)
                capture(.receiptsEvidenceConfirm)
                // Never attach: cancel the confirmation.
                alert.buttons["Cancel"].tap()
                settle(0.8)
            } else {
                skip(.receiptsEvidenceConfirm, "Evidence confirmation did not appear")
            }
        } else {
            skip(.receiptsEvidenceConfirm, "No evidence suggestion on this receipt")
        }

        scrollToTop()
        let inGroup = app.buttons["In group"]
        if scrollTo(inGroup), waitForEnabled(inGroup) {
            inGroup.tap()
            if app.navigationBars["Group"].waitForExistence(timeout: 10) {
                waitForSpinners()
                settle()
                capture(.receiptsGroup)
            } else {
                skip(.receiptsGroup, "Group sheet did not open")
            }
            closeSheet(button: "Done")
        } else {
            skip(.receiptsGroup, "This receipt is not in a group")
        }
    }

    // MARK: - 18–23 Budget

    private func budget() {
        let screens: [Screen] = [.budget, .budgetCurrencyMenu, .budgetAnalytics, .budgetTransactions, .budgetCategory]
        defer { skip(.budgetError, "Needs a forced budget error") }
        guard let open = toolbarButton("Budget") else {
            screens.forEach { skip($0, "No Budget button (budget unavailable for this account)") }
            return
        }
        open.tap()
        let previousMonth = app.buttons["Previous month"]
        guard previousMonth.waitForExistence(timeout: 30) else {
            let visible = visibleSummary()
            screens.forEach { skip($0, "Budget did not load (error or access denied); visible: \(visible)") }
            closeSheet()
            return
        }
        waitForSpinners()
        settle()
        capture(.budget)

        let currency = app.buttons["Currency"]
        if currency.exists {
            currency.tap()
            settle()
            capture(.budgetCurrencyMenu)
            dismissMenu()
        } else {
            skip(.budgetCurrencyMenu, "Only one currency this month (no currency menu)")
        }

        if scrollTo(app.staticTexts["Total"]) {
            settle()
            capture(.budgetAnalytics)
        } else {
            skip(.budgetAnalytics, "No analytics (Total) card")
        }

        if scrollTo(app.staticTexts["Transactions"]) {
            settle()
            capture(.budgetTransactions)
        } else {
            skip(.budgetTransactions, "No Transactions card in Budget")
        }

        scrollToTop()
        let category = app.buttons["budget.categoryRow"].firstMatch
        if scrollTo(category) {
            // The page's title is the category name, so its scroll view identifier is the marker.
            if drillDown(category, expecting: marker("budget.categoryDetail")) {
                waitForSpinners()
                settle()
                capture(.budgetCategory)
                goBack()
            } else {
                skip(.budgetCategory, "Category transactions did not open; visible: \(visibleSummary())")
            }
        } else {
            skip(.budgetCategory, "No tappable budget category this month")
        }
        closeSheet()
    }

    // MARK: - 39–42 Alarm

    /// Arms and disarms the devstack's alarm, and leaves it disarmed. Its texts stay out of the output: they name
    /// the household members, and the credential scan rejects the account's name.
    private func alarm() {
        let screens: [Screen] = [.alarm, .alarmArmConfirm, .alarmArmed, .alarmDevices]
        guard let open = toolbarButton("Alarm") else {
            screens.forEach { skip($0, "No Alarm button (no alarm.view for this account)") }
            return
        }
        open.tap()
        let armed = app.descendants(matching: .any)["alarm.armed"].firstMatch
        guard app.navigationBars["Alarm"].waitForExistence(timeout: 10), armed.waitForExistence(timeout: 20) else {
            screens.forEach { skip($0, "The alarm did not load") }
            closeSheet()
            return
        }
        waitForSpinners()
        // An interrupted run can leave it armed, and hestia keeps the mode.
        if canControlAlarm, modeSegment("Armed").isSelected { disarm() }
        settle()
        capture(.alarm)

        if setMode("Armed", confirm: "Arm", capturing: .alarmArmConfirm) {
            if app.staticTexts["The alarm is armed"].waitForExistence(timeout: 10) {
                settle()
                capture(.alarmArmed)
            } else {
                skip(.alarmArmed, "The alarm did not arm")
            }
        } else {
            skip(.alarmArmConfirm, "No confirmation for Armed (read-only)")
            skip(.alarmArmed, "The alarm was not armed")
        }
        if canControlAlarm { disarm() }

        let devices = app.buttons["alarm.devices"].firstMatch
        if scrollTo(devices), drillDown(devices, expecting: app.navigationBars["Presence devices"]) {
            waitForSpinners()
            settle()
            capture(.alarmDevices)
            goBack()
        } else {
            skip(.alarmDevices, "Presence devices did not open (no alarm.control, or an older server)")
        }
        closeSheet()
    }

    private func modeSegment(_ mode: String) -> XCUIElement { app.segmentedControls.buttons[mode].firstMatch }

    private var canControlAlarm: Bool { !app.staticTexts["You can view the alarm but not change it."].exists }

    /// `scripts/uat.sh` also reads the mode from hestia's database, whatever the app shows.
    private func disarm() {
        let disarmed = modeSegment("Disarmed")
        _ = setMode("Disarmed", confirm: "Disarm")
        let deadline = Date().addingTimeInterval(15)
        while !(disarmed.exists && disarmed.isEnabled && disarmed.isSelected), Date() < deadline { settle(0.25) }
        XCTAssertTrue(disarmed.exists && disarmed.isEnabled && disarmed.isSelected
                      && app.staticTexts["The alarm is not armed"].waitForExistence(timeout: 5),
                      "The devstack's alarm was left armed")
    }

    private func setMode(_ mode: String, confirm: String, capturing screen: Screen? = nil) -> Bool {
        let segment = modeSegment(mode)
        guard segment.waitForExistence(timeout: 5), waitForEnabled(segment), !segment.isSelected else { return false }
        segment.tap()
        let button = app.buttons[confirm].firstMatch
        guard button.waitForExistence(timeout: 5) else { return false }
        settle(0.8)
        if let screen { capture(screen) }
        button.tap()
        return true
    }

    // MARK: - 24–30 Pairing and Add receipt

    private func pairing() {
        defer { skip(.pairQRScanner, "Needs a camera") }
        if let pair = toolbarButton("Pair iPhone", wait: 1) {
            pair.tap()
            capturePairingSheet()
            return
        }
        // Already paired (sign-in pairs automatically): the sheet opens from Settings.
        guard let open = toolbarButton("Settings") else {
            skip(.pairDevice, "No Settings button")
            return
        }
        open.tap()
        let pairAgain = app.buttons["Pair again"]
        if scrollTo(pairAgain), waitForEnabled(pairAgain) {
            pairAgain.tap()
            capturePairingSheet()
        } else {
            skip(.pairDevice, "Paired, and Settings offers no Pair again on this server")
        }
        closeSheet()
    }

    private func capturePairingSheet() {
        if waitForAny([app.navigationBars["Pair iPhone"], app.navigationBars["Pair again"]], timeout: 10) {
            settle()
            capture(.pairDevice)
        } else {
            skip(.pairDevice, "Pairing sheet did not open")
        }
        // Never pair from UAT: cancel the sheet.
        closeSheet(button: "Cancel")
    }

    private func addReceipt() {
        let later: [Screen] = [.addReceiptLong, .addReceiptText, .addReceiptReview]
        defer { skip(.addReceiptSaved, "Would save a receipt (UAT never writes confirmed data)") }
        guard let open = toolbarButton("Add receipt", wait: 1) else {
            skip(.addReceipt, "No Add receipt button (iPhone not paired for receipts)")
            later.forEach { skip($0, "Add receipt unavailable") }
            return
        }
        open.tap()
        guard app.navigationBars["Add receipt"].waitForExistence(timeout: 10) else {
            skip(.addReceipt, "Add receipt sheet did not open; visible: \(visibleSummary())")
            later.forEach { skip($0, "Add receipt unavailable") }
            return
        }
        settle()
        capture(.addReceipt)

        let long = app.buttons["Scan a long receipt"]
        if long.exists {
            long.tap()
            settle()
            // Empty staging screen: adding photos needs a camera or photo library.
            capture(.addReceiptLong)
            let startOver = app.buttons["Start over"]
            if scrollTo(startOver) { startOver.tap() }
            settle(0.8)
        } else {
            skip(.addReceiptLong, "No Scan a long receipt option")
        }

        let paste = app.buttons["Paste text"]
        guard scrollTo(paste) else {
            skip(.addReceiptText, "No Paste text option")
            skip(.addReceiptReview, "Recognised text step unavailable")
            closeSheet(button: "Cancel")
            return
        }
        paste.tap()
        // The UAT seam fills the editor with the synthetic receipt (no pasteboard, no typing).
        guard app.staticTexts["Recognised text"].waitForExistence(timeout: 10), app.textViews.firstMatch.exists else {
            skip(.addReceiptText, "Recognised text step did not open")
            skip(.addReceiptReview, "Recognised text step unavailable")
            closeSheet(button: "Cancel")
            return
        }
        // Exactly the fixture, so nothing else (e.g. the pasteboard) can have filled the editor.
        let editorText = app.textViews.firstMatch.value as? String
        guard editorText == Self.syntheticReceipt else {
            XCTFail("The receipt editor does not hold exactly the synthetic fixture")
            skip(.addReceiptText, "Editor text is not the synthetic fixture")
            skip(.addReceiptReview, "Recognised text step unavailable")
            closeSheet(button: "Cancel")
            return
        }
        settle()
        capture(.addReceiptText)

        // Read receipt asks hestia to parse the synthetic text into a draft;
        // Cancel abandons that draft. Save receipt is never tapped.
        let read = app.buttons["Read receipt"]
        if scrollTo(read) {
            read.tap()
            // The form's first field: its last rows exist only once they are scrolled to.
            let shop = app.textFields.matching(NSPredicate(format: "label == %@ OR placeholderValue == %@", "Shop", "Shop")).firstMatch
            if shop.waitForExistence(timeout: 30) {
                waitForSpinners()
                settle()
                capture(.addReceiptReview)
            } else {
                skip(.addReceiptReview, "Server did not return a parsed receipt")
            }
        } else {
            skip(.addReceiptReview, "No Read receipt button")
        }
        closeSheet(button: "Cancel")
    }

    // MARK: - 31–33 Calendar

    private func calendar() {
        guard let open = toolbarButton("Calendar") else {
            [Screen.calendar, .calendarGroupMenu, .calendarEmpty]
                .forEach { skip($0, "No Calendar button (calendar unavailable on this server)") }
            return
        }
        open.tap()
        guard app.navigationBars["Agenda"].waitForExistence(timeout: 15) else {
            [Screen.calendar, .calendarGroupMenu, .calendarEmpty].forEach { skip($0, "Agenda sheet did not open; visible: \(visibleSummary())") }
            closeSheet()
            return
        }
        waitForSpinners()
        settle()
        // The app closes the sheet by itself if hestia refuses the agenda.
        guard app.navigationBars["Agenda"].exists else {
            [Screen.calendar, .calendarGroupMenu, .calendarEmpty].forEach { skip($0, "The agenda closed while loading") }
            return
        }
        capture(.calendar)

        let group = app.navigationBars.buttons["Group"]
        if group.exists {
            group.tap()
            settle()
            capture(.calendarGroupMenu)
            dismissMenu()
        } else {
            skip(.calendarGroupMenu, "Only one calendar group (no group menu)")
        }

        if app.staticTexts["No upcoming events"].exists {
            capture(.calendarEmpty)
        } else {
            let failures = ["Calendars are off in hestia", "Calendars are unavailable right now", "Couldn’t load agenda"]
            if let failure = failures.first(where: { app.staticTexts[$0].exists }) {
                skip(.calendarEmpty, "The agenda did not load: \(failure)")
            } else if app.activityIndicators.firstMatch.exists {
                skip(.calendarEmpty, "The agenda was still loading")
            } else {
                skip(.calendarEmpty, "The seed has upcoming events")
            }
        }
        closeSheet()
    }

    // MARK: - 34–36 Settings

    private func settings() {
        guard let open = toolbarButton("Settings") else {
            [Screen.settings, .settingsLanguage, .settingsUnpair].forEach { skip($0, "No Settings button") }
            return
        }
        open.tap()
        guard app.navigationBars["Settings"].waitForExistence(timeout: 10) else {
            [Screen.settings, .settingsLanguage, .settingsUnpair].forEach { skip($0, "Settings sheet did not open; visible: \(visibleSummary())") }
            return
        }
        settle()
        capture(.settings)

        let language = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Language")).firstMatch
        if scrollTo(language) {
            language.tap()
            settle()
            // Open the menu only; the selection is left unchanged.
            capture(.settingsLanguage)
            dismissMenu()
        } else {
            skip(.settingsLanguage, "No Language picker")
        }

        let unpair = app.buttons["Unpair phone"]
        if scrollTo(unpair) {
            settle()
            // Never unpair from UAT: the paired Receipts section is the shot.
            capture(.settingsUnpair)
        } else {
            skip(.settingsUnpair, "iPhone is not paired for receipts")
        }
        closeSheet()
    }

    // MARK: - 38 relaunch, 37 sign out

    private func relaunchPersisted() throws {
        try verifyRelaunchPersisted()
        capture(.relaunchPersisted)
    }

    private func signOut() throws {
        try performSignOut()
        capture(.signedOut)
    }

    private func capture(_ screen: Screen) {
        saveScreenshot(named: screen.rawValue)
        captured.insert(screen)
    }

    private func skip(_ screen: Screen, _ reason: String) {
        guard !captured.contains(screen), !skipped.contains(where: { $0.0 == screen }) else { return }
        skipped.append((screen, reason))
        log("Skipped \(screen.rawValue): \(reason)")
    }

    /// Lists every screen without a PNG: explicit skips with their reason, and
    /// any screen a failed run never reached.
    private func writeSkippedList() {
        for screen in Screen.allCases where !captured.contains(screen) {
            skip(screen, "Not reached (the run stopped earlier)")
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
