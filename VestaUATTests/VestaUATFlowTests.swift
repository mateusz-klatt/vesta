import XCTest

/// Opt-in UAT walkthrough against a LOCAL dev hestia (see docs/UAT.md).
///
/// Run only through `scripts/uat.sh` / `make uat`; the Vesta scheme (and so
/// `make test` and CI) never includes this target. Every captured step writes
/// `NN-<screen>-ios.png` to `UAT_OUT_DIR` and attaches the same image to the
/// result. A screen the seed can't reach (or that needs a camera, a second
/// account, a forced error or a data write) is skipped with a logged reason and
/// listed in `UAT_OUT_DIR/skipped-ios.txt`. Android mirrors the NN names.
@MainActor
final class VestaUATFlowTests: XCTestCase {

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
    }

    struct UATFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Loopback port with nothing listening: a deterministic, local-only
    /// connection failure for 03-connect-failed (no data written anywhere).
    private static let unreachableOrigin = "https://localhost:9"

    /// Launch-environment keys of the app's UAT-configuration seams (`Vesta/Services/UATSeam.swift`).
    private static let credentialsFileKey = "VESTA_UAT_CREDENTIALS_FILE"
    private static let originKey = "VESTA_UAT_ORIGIN"
    private static let receiptTextKey = "VESTA_UAT_RECEIPT_TEXT"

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

    private let app = XCUIApplication()
    private var outDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vesta-uat")
    private var skipped: [(Screen, String)] = []
    private var captured: Set<Screen> = []
    /// Set once this run's sign-in may have succeeded, cleared by the final sign-out; the
    /// teardown signs out whenever it is still set, so a failed run leaves no session or pairing.
    private var mayBeSignedIn = false

    func testUATFlow() async throws {
        try await runFlow()
    }

    private func runFlow() async throws {
        let env = ProcessInfo.processInfo.environment
        let baseURL = env["UAT_BASE_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://localhost:8443"
        guard let dir = env["UAT_OUT_DIR"], !dir.isEmpty else {
            throw UATFailure(description: "UAT_OUT_DIR is not set; run through scripts/uat.sh (docs/UAT.md)")
        }
        outDir = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { writeSkippedList() }
        addTeardownBlock { @MainActor [weak self] in self?.signOutIfStillSignedIn() }

        // Confinement is enforced here too, not only in scripts/uat.sh, so a direct scheme run
        // refuses on its own: loopback origin, and a reachable hestia there (an https devstack is
        // reachable only when its CA is in this simulator's keychain), all before any credential
        // path is handed to the app. The app seam then also checks the origin and the account.
        try require(Self.isLoopbackOrigin(baseURL), "UAT_BASE_URL must be a loopback origin (docs/UAT.md)")
        try await requireDevstack(baseURL)

        // Only the path travels: the UAT-configuration app seam reads the file and signs in itself,
        // so no credential value ever passes through an XCTest action or this runner.
        guard let credentialsPath = env["UAT_CREDENTIALS_FILE"], !credentialsPath.isEmpty else {
            throw UATFailure(description: "UAT_CREDENTIALS_FILE is not set (see docs/UAT.md)")
        }

        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        // "Paste text" gets this synthetic text from the UAT seam; the pasteboard is never read.
        app.launchEnvironment[Self.receiptTextKey] = Self.syntheticReceipt
        app.launch()

        try connectAndSignIn(baseURL: baseURL, credentialsPath: credentialsPath)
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
        app.terminate()
        app.launchEnvironment[Self.credentialsFileKey] = credentialsPath
        app.launchEnvironment[Self.originKey] = baseURL
        mayBeSignedIn = true
        app.launch()

        if !settingsButton.waitForExistence(timeout: 60) {
            throw UATFailure(description: "UAT sign-in did not reach Home (unreadable credentials file, "
                             + "wrong credentials or server down; docs/UAT.md); visible: \(visibleSummary())")
        }
        dismissInterruptions()
        waitForSpinners()
        settle()
        dismissInterruptions()
        capture(.home)
    }

    private func enterServer(_ origin: String) {
        let field = app.textFields["connect.serverURL"]
        guard field.waitForExistence(timeout: 10) else { return }
        replaceText(in: field, with: origin)
        app.buttons["connect.saveServer"].tap()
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
        settle()
        capture(.addReceiptText)

        // Read receipt asks hestia to parse the synthetic text into a draft;
        // Cancel abandons that draft. Save receipt is never tapped.
        let read = app.buttons["Read receipt"]
        if scrollTo(read) {
            read.tap()
            if app.buttons["Back to text"].waitForExistence(timeout: 30) {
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
            skip(.calendarEmpty, "The seed has upcoming events")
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

        let unpair = app.buttons["Unpair iPhone"]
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
        app.terminate()
        // No seam sign-in from here on: 38 must prove persistence and 37 must stay signed out.
        app.launchEnvironment.removeValue(forKey: Self.credentialsFileKey)
        app.launchEnvironment.removeValue(forKey: Self.originKey)
        app.launch()
        let settingsButton = app.buttons["Settings"]
        if !waitForAny([settingsButton, app.textFields["connect.username"]], timeout: 30) {
            throw UATFailure(description: "App did not finish launching after relaunch; visible: \(visibleSummary())")
        }
        try require(settingsButton.exists && !app.textFields["connect.username"].exists,
                    "Session did not persist across relaunch (login screen shown)")
        dismissInterruptions()
        waitForSpinners()
        settle()
        capture(.relaunchPersisted)
    }

    private func signOut() throws {
        try signOutThroughSettings()
        try require(waitForAny([app.textFields["connect.username"], app.textFields["connect.serverURL"]], timeout: 20),
                    "Login/server screen did not return after sign-out")
        try require(!app.buttons["Settings"].exists, "Home still visible after sign-out")
        mayBeSignedIn = false
        settle()
        capture(.signedOut)
    }

    /// Teardown after a failed run: relaunch without the sign-in seam and sign out if a session
    /// survived, which also revokes the receipt device this run paired (AppState.signOut).
    private func signOutIfStillSignedIn() {
        guard mayBeSignedIn else { return }
        log("Run did not finish; signing out to revoke this run's session and pairing")
        app.terminate()
        app.launchEnvironment.removeValue(forKey: Self.credentialsFileKey)
        app.launchEnvironment.removeValue(forKey: Self.originKey)
        app.launch()
        let settingsButton = app.buttons["Settings"]
        guard waitForAny([settingsButton, app.textFields["connect.username"], app.textFields["connect.serverURL"]],
                         timeout: 30), settingsButton.exists else { return }
        returnHome()
        do {
            try signOutThroughSettings()
            if waitForAny([app.textFields["connect.username"], app.textFields["connect.serverURL"]], timeout: 20) {
                mayBeSignedIn = false
                log("Signed out in teardown")
            }
        } catch {
            log("Teardown sign-out failed: \(error)")
        }
        // Give the scheduled revoke/logout requests time to reach the server.
        settle(3)
    }

    /// Loopback only: `localhost`, a numeric IPv4 literal in 127.0.0.0/8, or `::1`
    /// (mirrors `UATSeam.isLoopbackOrigin` in the app).
    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/",
              var host = url.host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        let values = octets.compactMap { octet -> Int? in
            guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy({ $0.isASCII && $0.isNumber }),
                  octet == "0" || !octet.hasPrefix("0"), let value = Int(octet), value <= 255 else { return nil }
            return value
        }
        return octets.count == 4 && values.count == 4 && values[0] == 127
    }

    /// The origin must answer hestia's public features probe (`auth_contract`) from this simulator.
    private func requireDevstack(_ origin: String) async throws {
        guard let url = URL(string: origin)?.appendingPathComponent("api/auth/features") else {
            throw UATFailure(description: "UAT_BASE_URL is not a URL")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(from: url)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            try require((response as? HTTPURLResponse)?.statusCode == 200 && object?["auth_contract"] != nil,
                        "UAT_BASE_URL did not answer like a hestia devstack")
        } catch let error as UATFailure {
            throw error
        } catch {
            throw UATFailure(description: "Devstack probe failed (server down, or its CA missing from this simulator): "
                             + "\(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func signOutThroughSettings() throws {
        guard let open = toolbarButton("Settings") else { throw UATFailure(description: "Settings button not found") }
        open.tap()
        let signOut = app.buttons["Sign out"]
        try require(signOut.waitForExistence(timeout: 10), "Sign out button not found")
        scrollTo(signOut)
        signOut.tap()
    }

    /// Home toolbar button by accessibility label; falls back to an overflow menu.
    private func toolbarButton(_ label: String, wait: TimeInterval = 3) -> XCUIElement? {
        let inBar = app.navigationBars.buttons[label]
        if inBar.waitForExistence(timeout: wait) { return inBar }
        let more = app.navigationBars.buttons["More"]
        if more.exists {
            more.tap()
            let item = app.buttons[label]
            if item.waitForExistence(timeout: 3) { return item }
            dismissMenu()
        }
        return nil
    }

    /// Closes whatever a previous section left open (sheets, pushed pages, menus) until Home's
    /// Settings toolbar button is hittable again, so one stuck sheet can't skip every later section.
    private func returnHome() {
        let home = app.navigationBars.buttons["Settings"]
        for _ in 0..<6 {
            let bar = app.navigationBars.firstMatch
            // A pushed page (e.g. Receipt groups) keeps Home's toolbar visible, so pop it first.
            // The pushed page's back button need not sit in the first navigation bar (Home's "Rooms" bar can come first).
            let back = app.buttons["BackButton"].firstMatch
            if back.exists && back.isHittable {
                back.tap()
            } else if let close = ["Done", "Cancel", "Close"].lazy.map({ bar.buttons[$0].exists ? bar.buttons[$0] : self.app.navigationBars.buttons[$0].firstMatch })
                        .first(where: { $0.exists && $0.isHittable }) {
                close.tap()
            } else if home.exists && home.isHittable {
                return
            } else {
                app.swipeDown(velocity: .fast)
            }
            settle(1)
        }
    }

    private func closeSheet(button: String = "Done") {
        let close = app.navigationBars.buttons[button].firstMatch
        if close.waitForExistence(timeout: 5) {
            close.tap()
        } else {
            app.swipeDown(velocity: .fast)
        }
        settle(1)
    }

    /// Pops a pushed page with the system back button (never the first nav-bar button,
    /// which could be a toolbar action). A miss is logged; `returnHome()` recovers later.
    private func goBack() {
        let back = app.buttons["BackButton"].firstMatch
        if back.waitForExistence(timeout: 5) && back.isHittable {
            back.tap()
        } else {
            log("No back button to pop the current page")
        }
        settle(1)
    }

    /// Taps a drill-down row and waits for its destination marker; retries once with a
    /// coordinate tap (plain-style list buttons sometimes ignore the element tap).
    private func drillDown(_ row: XCUIElement, expecting destination: XCUIElement) -> Bool {
        row.tap()
        if destination.waitForExistence(timeout: 6) { return true }
        guard row.exists && row.isHittable else { return false }
        log("Drill-down did not open on the first tap; retrying with a coordinate tap")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        return destination.waitForExistence(timeout: 8)
    }

    /// A destination-specific accessibility identifier, whatever the element type.
    private func marker(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Closes an open menu without choosing anything (tap above the content).
    private func dismissMenu() {
        // Left edge at title height: outside trailing-anchored menus, and never on a control
        // (a status-bar tap does not dismiss menus on iOS 26).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        settle(0.8)
    }

    @discardableResult
    private func scrollTo(_ element: XCUIElement, maxSwipes: Int = 8) -> Bool {
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return true }
            app.swipeUp(velocity: .slow)
        }
        return element.exists && element.isHittable
    }

    private func scrollToTop() {
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        settle(0.5)
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        // Tapping the trailing edge puts the cursor at the end before deleting.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
    }

    private func waitForAny(_ elements: [XCUIElement], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if elements.contains(where: { $0.exists }) { return true }
            settle(0.25)
        } while Date() < deadline
        return false
    }

    private func waitForEnabled(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !element.isEnabled && Date() < deadline { settle(0.25) }
        return element.isEnabled
    }

    private func waitForSpinners(timeout: TimeInterval = 15) {
        _ = app.activityIndicators.firstMatch.waitForNonExistence(timeout: timeout)
    }

    /// In-app alerts (e.g. the receipt "paired as a new device" notice) and the
    /// system save-password prompt would otherwise cover the next screen.
    private func dismissInterruptions() {
        for _ in 0..<3 {
            let alert = app.alerts.firstMatch
            if alert.exists {
                let button = ["OK", "Not Now", "Cancel"].map { alert.buttons[$0] }.first(where: { $0.exists })
                    ?? alert.buttons.firstMatch
                log("Dismissing alert: \(alert.label)")
                button.tap()
                settle(0.5)
                continue
            }
            let notNow = app.buttons["Not Now"]
            if notNow.exists {
                log("Dismissing save-password prompt")
                notNow.tap()
                settle(0.5)
                continue
            }
            return
        }
    }

    /// Labels of static texts, buttons and alerts only, never text-field values, so no secret can leak.
    private func visibleSummary() -> String {
        let bars = app.navigationBars.allElementsBoundByIndex.map { "bar:\($0.identifier)" }
        let alerts = app.alerts.allElementsBoundByIndex.map { "alert:\($0.label)" }
        let sheets = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.allElementsBoundByIndex.map { "system:\($0.label)" }
        let texts = app.staticTexts.allElementsBoundByIndex.prefix(25).map(\.label)
        let buttons = app.buttons.allElementsBoundByIndex.prefix(15).map { "[\($0.identifier.isEmpty ? $0.label : $0.identifier)]" }
        return (bars + alerts + sheets + texts + buttons).filter { !$0.isEmpty }.joined(separator: " | ")
    }

    private func settle(_ seconds: TimeInterval = 1.5) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func capture(_ screen: Screen) {
        let shot = XCUIScreen.main.screenshot()
        let file = outDir.appendingPathComponent("\(screen.rawValue)-ios.png")
        do {
            try shot.pngRepresentation.write(to: file, options: .atomic)
        } catch {
            XCTFail("Could not write \(file.lastPathComponent): \(error.localizedDescription)")
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "\(screen.rawValue)-ios"
        attachment.lifetime = .keepAlways
        add(attachment)
        captured.insert(screen)
        log("Captured \(screen.rawValue)")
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
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw UATFailure(description: message) }
    }

    private func log(_ message: String) {
        print("UAT: \(message)")
    }
}
