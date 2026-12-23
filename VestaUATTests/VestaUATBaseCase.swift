import Darwin
import Security
import XCTest

/// Shared harness for opt-in XCUITest suites under `VestaUATTests` (`make uat`, docs/UAT.md).
///
/// Subclasses (`VestaUATFlowTests`, `VestaAlarmUATTests`) inherit the scripts/uat.sh handshake,
/// loopback TLS pinning probe, sign-in/relaunch/sign-out lifecycle, teardown revocation safety,
/// and UI navigation helpers without duplicating boilerplate.
@MainActor
class VestaUATBaseCase: XCTestCase {
    struct UATFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Loopback port with nothing listening: a deterministic, local-only
    /// connection failure for 03-connect-failed (no data written anywhere).
    static let unreachableOrigin = "https://127.0.0.1:9"

    /// Launch-environment keys of the app's UAT-configuration seams (`Vesta/Services/UATSeam.swift`).
    static let credentialsFileKey = "VESTA_UAT_CREDENTIALS_FILE"
    static let originKey = "VESTA_UAT_ORIGIN"
    static let receiptTextKey = "VESTA_UAT_RECEIPT_TEXT"
    static let caCertKey = "VESTA_UAT_CA_CERT"
    static let runTokenKey = "VESTA_UAT_RUN_TOKEN"
    static let handshakeFileKey = "VESTA_UAT_HANDSHAKE_FILE"
    static let resetKey = "VESTA_UAT_RESET"

    struct Handshake {
        let file: String
        let token: String
        let baseURL: String
        let stage: String
        let credentials: String
        let caCert: String
        let alarmPlan: String?
        let alarmControl: String?
    }

    /// The scripts/uat.sh handshake: `UAT_RUN_TOKEN` (64 hex) must equal the `token=` line of
    /// `UAT_HANDSHAKE_FILE`, a regular 0600 file owned by this user; every path comes from it.
    static func readHandshake(environment: [String: String]) throws -> Handshake {
        let refuse = UATFailure(description: "No valid scripts/uat.sh handshake; run `make uat` (docs/UAT.md)")
        guard let token = environment["UAT_RUN_TOKEN"], token.count == 64,
              token.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let file = environment["UAT_HANDSHAKE_FILE"], !file.isEmpty,
              isPrivateOwnedRegularFile(file, mode: 0o600),
              let text = try? String(contentsOfFile: file, encoding: .utf8) else { throw refuse }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
        }
        guard values["token"] == token, let baseURL = values["base_url"], let stage = values["stage"],
              let credentials = values["credentials"], let caCert = values["ca"],
              ![baseURL, stage, credentials, caCert].contains(where: \.isEmpty) else { throw refuse }
        let alarmPlan = values["alarm_plan"].flatMap { $0.isEmpty ? nil : $0 }
        let alarmControl = values["alarm_control"].flatMap { $0.isEmpty ? nil : $0 }
        return Handshake(file: file, token: token, baseURL: baseURL, stage: stage,
                         credentials: credentials, caCert: caCert,
                         alarmPlan: alarmPlan, alarmControl: alarmControl)
    }

    /// True only when `path` itself (without following a final symlink) is a regular file owned by
    /// this user with exact POSIX permissions `mode`. Does not reject macOS system symlinks such as
    /// `/var -> private/var` inside `TMPDIR`.
    static func isPrivateOwnedRegularFile(_ path: String, mode: mode_t) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
            && st.st_uid == getuid()
            && (st.st_mode & 0o7777) == mode
    }

    /// True only when `path` is an absolute path with no symlink component, pointing to a directory
    /// owned by this user with exact POSIX permissions `mode`.
    static func isPrivateOwnedDirectory(_ path: String, mode: mode_t = 0o700) -> Bool {
        guard let st = lstatNoSymlinks(path) else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
            && st.st_uid == getuid()
            && (st.st_mode & 0o7777) == mode
    }

    /// Walks every path component with `lstat`, rejecting relative paths, `.` / `..`, and any symlink.
    static func lstatNoSymlinks(_ path: String) -> stat? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        var prefix = ""
        var info = stat()
        for part in parts {
            if part == "." || part == ".." { return nil }
            prefix += "/" + part
            guard Darwin.lstat(prefix, &info) == 0 else { return nil }
            if (info.st_mode & S_IFMT) == S_IFLNK { return nil }
        }
        return info
    }

    /// https to a literal loopback IP only: a numeric IPv4 literal in 127.0.0.0/8 or `::1`; never the
    /// name `localhost` or plain http (mirrors `UATSeam.isPinnedLoopbackOrigin` in the app).
    static func isPinnedLoopbackOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), url.scheme?.lowercased() == "https", url.user == nil,
              url.password == nil, url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/",
              var host = url.host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        let values = octets.compactMap { octet -> Int? in
            guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy({ $0.isASCII && $0.isNumber }),
                  octet == "0" || !octet.hasPrefix("0"), let value = Int(octet), value <= 255 else { return nil }
            return value
        }
        return octets.count == 4 && values.count == 4 && values[0] == 127
    }

    let app = XCUIApplication()
    var outDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vesta-uat")
    /// Set once this run's sign-in may have succeeded, cleared by the final sign-out; the
    /// teardown signs out whenever it is still set, so a failed run leaves no session or pairing.
    var mayBeSignedIn = false

    /// Validates the handshake, checks loopback TLS pinning against the devstack, and configures
    /// the app's launch environment (excluding `resetKey`, which callers set for first launch).
    func prepareHarness(receiptText: String? = nil) async throws -> Handshake {
        let handshake = try Self.readHandshake(environment: ProcessInfo.processInfo.environment)
        outDir = URL(fileURLWithPath: handshake.stage, isDirectory: true)
        var isDirectory: ObjCBool = false
        try require(FileManager.default.fileExists(atPath: handshake.stage, isDirectory: &isDirectory)
                    && isDirectory.boolValue, "The handshake's staging dir does not exist")
        addTeardownBlock { @MainActor [weak self] in self?.signOutIfStillSignedIn() }

        try require(Self.isPinnedLoopbackOrigin(handshake.baseURL),
                    "The base URL must be https to a literal loopback IP, e.g. https://127.0.0.1:8443 (docs/UAT.md)")
        guard let caData = FileManager.default.contents(atPath: handshake.caCert),
              let anchor = SecCertificateCreateWithData(nil, caData as CFData) else {
            throw UATFailure(description: "The devstack CA (DER) named by the handshake is unreadable")
        }
        try await requireDevstack(handshake.baseURL, anchor: anchor)

        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment[Self.runTokenKey] = handshake.token
        app.launchEnvironment[Self.handshakeFileKey] = handshake.file
        if let receiptText {
            app.launchEnvironment[Self.receiptTextKey] = receiptText
        }
        app.launchEnvironment[Self.caCertKey] = handshake.caCert
        return handshake
    }

    /// The origin must answer hestia's public features probe (`auth_contract`) from this simulator,
    /// over TLS trusted only through the devstack CA, with no proxy and no redirect followed.
    func requireDevstack(_ origin: String, anchor: SecCertificate) async throws {
        guard let url = URL(string: origin)?.appendingPathComponent("api/auth/features") else {
            throw UATFailure(description: "UAT_BASE_URL is not a URL")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration, delegate: PinnedProbeDelegate(anchor: anchor),
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(from: url)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            try require((response as? HTTPURLResponse)?.statusCode == 200 && object?["auth_contract"] != nil,
                        "UAT_BASE_URL did not answer like a hestia devstack (redirects are refused)")
        } catch let error as UATFailure {
            throw error
        } catch {
            throw UATFailure(description: "Devstack probe failed (server down, or not trusted through UAT_CA_CERT): "
                             + "\(error.localizedDescription)")
        }
    }

    /// Hook called by `signOutIfStillSignedIn()` before relaunching to sign out on an interrupted run.
    func prepareForTeardownSignOut() {}

    /// Terminates and relaunches the app with the UAT credentials seam once the login screen is open.
    func signInThroughSeam(baseURL: String, credentialsPath: String) throws {
        app.terminate()
        app.launchEnvironment[Self.credentialsFileKey] = credentialsPath
        app.launchEnvironment[Self.originKey] = baseURL
        mayBeSignedIn = true
        app.launch()

        let settingsButton = app.buttons["Settings"]
        if !settingsButton.waitForExistence(timeout: 60) {
            throw UATFailure(description: "UAT sign-in did not reach Home (unreadable credentials file, "
                             + "wrong credentials or server down; docs/UAT.md); visible: \(visibleSummary())")
        }
        dismissInterruptions()
        waitForSpinners()
        settle()
        dismissInterruptions()
    }

    func enterServer(_ origin: String) {
        let field = app.textFields["connect.serverURL"]
        guard field.waitForExistence(timeout: 10) else { return }
        replaceText(in: field, with: origin)
        app.buttons["connect.saveServer"].tap()
    }

    func verifyRelaunchPersisted() throws {
        app.terminate()
        app.launchEnvironment.removeValue(forKey: Self.credentialsFileKey)
        app.launchEnvironment.removeValue(forKey: Self.originKey)
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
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
    }

    func performSignOut() throws {
        try signOutThroughSettings()
        try require(waitForAny([app.textFields["connect.username"], app.textFields["connect.serverURL"]], timeout: 20),
                    "Login/server screen did not return after sign-out")
        try require(!app.buttons["Settings"].exists, "Home still visible after sign-out")
        mayBeSignedIn = false
        settle()
    }

    /// Teardown after a failed run: relaunch without the sign-in seam and sign out if a session
    /// survived, which also revokes the receipt device this run paired (AppState.signOut).
    func signOutIfStillSignedIn() {
        guard mayBeSignedIn else { return }
        prepareForTeardownSignOut()
        log("Run did not finish; signing out to revoke this run's session and pairing")
        app.terminate()
        app.launchEnvironment.removeValue(forKey: Self.credentialsFileKey)
        app.launchEnvironment.removeValue(forKey: Self.originKey)
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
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

    // MARK: - Helpers

    func signOutThroughSettings() throws {
        guard let open = toolbarButton("Settings") else { throw UATFailure(description: "Settings button not found") }
        open.tap()
        let signOut = app.buttons["Sign out"]
        try require(app.navigationBars["Settings"].waitForExistence(timeout: 10), "Settings did not open")
        // The last row of a long form exists only once it is scrolled to.
        try require(scrollTo(signOut), "Sign out button not found")
        signOut.tap()
    }

    /// Home toolbar button by accessibility label; falls back to an overflow menu.
    func toolbarButton(_ label: String, wait: TimeInterval = 3) -> XCUIElement? {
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
    func returnHome() {
        let home = app.navigationBars.buttons["Settings"]
        for _ in 0..<6 {
            let bar = app.navigationBars.firstMatch
            let back = app.buttons["BackButton"].firstMatch
            if back.exists && back.isHittable {
                back.tap()
            } else if let close = ["Done", "Cancel", "Close"].lazy
                .map({ bar.buttons[$0].exists ? bar.buttons[$0] : self.app.navigationBars.buttons[$0].firstMatch })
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

    func closeSheet(button: String = "Done") {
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
    func goBack() {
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
    func drillDown(_ row: XCUIElement, expecting destination: XCUIElement) -> Bool {
        row.tap()
        if destination.waitForExistence(timeout: 6) { return true }
        guard row.exists && row.isHittable else { return false }
        log("Drill-down did not open on the first tap; retrying with a coordinate tap")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        return destination.waitForExistence(timeout: 8)
    }

    /// A destination-specific accessibility identifier, whatever the element type.
    func marker(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Closes an open menu without choosing anything (tap above the content).
    func dismissMenu() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        settle(0.8)
    }

    @discardableResult
    func scrollTo(_ element: XCUIElement, maxSwipes: Int = 8) -> Bool {
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return true }
            app.swipeUp(velocity: .slow)
        }
        return element.exists && element.isHittable
    }

    func scrollToTop() {
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        settle(0.5)
    }

    func replaceText(in field: XCUIElement, with text: String) {
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
    }

    func waitForAny(_ elements: [XCUIElement], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if elements.contains(where: { $0.exists }) { return true }
            settle(0.25)
        } while Date() < deadline
        return false
    }

    func waitForEnabled(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !element.isEnabled && Date() < deadline { settle(0.25) }
        return element.isEnabled
    }

    func waitForSpinners(timeout: TimeInterval = 15) {
        _ = app.activityIndicators.firstMatch.waitForNonExistence(timeout: timeout)
    }

    /// In-app alerts (e.g. the receipt "paired as a new device" notice) and the
    /// system save-password prompt would otherwise cover the next screen.
    func dismissInterruptions() {
        for _ in 0..<3 {
            let alert = app.alerts.firstMatch
            if alert.exists {
                let button = ["OK", "Not Now", "Cancel"].map { alert.buttons[$0] }.first(where: { $0.exists })
                    ?? alert.buttons.firstMatch
                log("Dismissing an alert")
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

    /// The app's own identifiers, fixed titles and counts only, never labels or field values: screens can name the
    /// household members, and the credential scan rejects output with the account's name.
    func visibleSummary() -> String {
        let fixed: Set = ["Add receipt", "Agenda", "Alarm", "Bank transaction", "Budget", "Group", "Pair again",
                          "Pair iPhone", "Presence devices", "Receipt groups", "Receipts", "Rooms", "Settings",
                          "Urządzenia zgłaszające obecność", "Ustawienia"]
        let titles = app.navigationBars.allElementsBoundByIndex.map(\.identifier)
        let bars = titles.map { "bar:\(fixed.contains($0) ? $0 : "other")" }
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.count
        let counts = ["alerts:\(app.alerts.count)", "system alerts:\(system)", "texts:\(app.staticTexts.count)"]
        let buttons = app.buttons.allElementsBoundByIndex.prefix(15).map(\.identifier).filter { !$0.isEmpty }.map { "[\($0)]" }
        return (bars + counts + buttons).joined(separator: " | ")
    }

    func settle(_ seconds: TimeInterval = 1.5) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func saveScreenshot(named stem: String) {
        let shot = XCUIScreen.main.screenshot()
        let file = outDir.appendingPathComponent("\(stem)-ios.png")
        do {
            try shot.pngRepresentation.write(to: file, options: .atomic)
        } catch {
            XCTFail("Could not write \(file.lastPathComponent): \(error.localizedDescription)")
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "\(stem)-ios"
        attachment.lifetime = .keepAlways
        add(attachment)
        log("Captured \(stem)")
    }

    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw UATFailure(description: message) }
    }

    func log(_ message: String) {
        print("UAT: \(message)")
    }
}

/// Probe-only delegate: trusts the server only through the devstack CA and follows no redirect.
private final class PinnedProbeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let anchor: SecCertificate

    init(anchor: SecCertificate) { self.anchor = anchor }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
