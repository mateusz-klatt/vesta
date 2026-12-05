import CryptoKit
import Foundation

/// Seams for the opt-in UAT flow (`make uat`, docs/UAT.md): sign-in and the receipt-text fixture.
///
/// The UI test passes only the credentials file's *path* (and the origin it expects) in the
/// app's launch environment; the app reads the file itself and signs in once, without putting
/// either value into a text field. So no value passes through an XCTest action (`typeText` is
/// recorded in the result bundle) or the accessibility tree (element values are logged in test
/// diagnostics). It signs in only to a loopback origin and only as the devstack's synthetic
/// fixture account (matched by SHA-256, so the name is not in the source).
///
/// Only the side-effect-free checks below are in every build, so they stay unit-tested. The hooks
/// that read the file and sign in (`takeCredentials`, called from `ConnectView`) or supply the
/// receipt text (`receiptTextFixture`, called from `ReceiptScanView`) are compiled
/// only with `VESTA_UAT`, which only the `UAT` build configuration of the `VestaUAT` scheme sets:
/// Debug and Release builds cannot sign in this way.
enum UATSeam {
    static let credentialsFileKey = "VESTA_UAT_CREDENTIALS_FILE"
    static let originKey = "VESTA_UAT_ORIGIN"
    static let receiptTextKey = "VESTA_UAT_RECEIPT_TEXT"

    /// SHA-256 of the user name `~/uat/vesta-dev/seed_budget.py` seeds (`TEST_USER`); scripts/uat.sh
    /// checks the same digest.
    static let fixtureUserSHA256 = "64f6e176f2fa663110c0a452387227222a25c46c9d8814fb915c18243f79fdd3"

    struct Credentials: Equatable {
        let user: String
        let password: String
    }

    /// The credentials file to sign in with, or `nil` unless the runner asked for a UAT sign-in
    /// against exactly the app's active origin and that origin is loopback.
    static func credentialsPath(environment: [String: String], activeOrigin: String) -> String? {
        guard let path = environment[credentialsFileKey], !path.isEmpty,
              let expected = environment[originKey].flatMap(URL.init(string:)),
              let active = URL(string: activeOrigin),
              isLoopbackOrigin(expected), isLoopbackOrigin(active),
              OriginMatcher.matches(expected, active) else { return nil }
        return path
    }

    /// The credentials for a UAT sign-in, or `nil` when none was requested for this origin
    /// or the file is missing or incomplete.
    static func credentials(environment: [String: String], activeOrigin: String,
                            fixtureDigest: String = fixtureUserSHA256,
                            read: (String) -> String?) -> Credentials? {
        guard let path = credentialsPath(environment: environment, activeOrigin: activeOrigin),
              let text = read(path), let credentials = parse(text),
              isFixtureUser(credentials.user, fixtureDigest: fixtureDigest) else { return nil }
        return credentials
    }

    /// Whether `user` is the devstack's synthetic fixture account.
    static func isFixtureUser(_ user: String, fixtureDigest: String = fixtureUserSHA256) -> Bool {
        sha256Hex(user) == fixtureDigest
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// An http(s) origin (no user info, path, query or fragment) whose host is `localhost`,
    /// a numeric IPv4 literal in 127.0.0.0/8, or `::1`.
    static func isLoopbackOrigin(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              var host = url.host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        let values = octets.compactMap { octet -> Int? in
            guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy(\.isASCII), octet.allSatisfy(\.isNumber),
                  octet == "0" || !octet.hasPrefix("0"), let value = Int(octet), value <= 255 else { return nil }
            return value
        }
        return values.count == 4 && values[0] == 127
    }

    /// `HESTIA_USER=…` / `HESTIA_PASSWORD=…` lines; other lines are ignored.
    static func parse(_ text: String) -> Credentials? {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            values[key] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        guard let user = values["HESTIA_USER"], !user.isEmpty,
              let password = values["HESTIA_PASSWORD"], !password.isEmpty else { return nil }
        return Credentials(user: user, password: password)
    }
}

#if VESTA_UAT
extension UATSeam {
    @MainActor private static var consumed = false

    /// This launch's single UAT sign-in: returned at most once per process, so a failed
    /// attempt is not retried every time the sign-in form reappears.
    @MainActor
    static func takeCredentials(activeOrigin: String) -> Credentials? {
        guard !consumed, let credentials = credentials(
            environment: ProcessInfo.processInfo.environment, activeOrigin: activeOrigin,
            read: { try? String(contentsOfFile: $0, encoding: .utf8) }) else { return nil }
        consumed = true
        return credentials
    }

    /// Synthetic receipt text the runner injects for "Paste text", so UAT never reads the pasteboard.
    static var receiptTextFixture: String? {
        ProcessInfo.processInfo.environment[receiptTextKey].flatMap { $0.isEmpty ? nil : $0 }
    }
}
#endif
