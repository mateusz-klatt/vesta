import CryptoKit
import Foundation
import Security

/// Seams for the opt-in UAT flow (`make uat`, docs/UAT.md): sign-in and the receipt-text fixture.
///
/// The UI test passes only the credentials file's *path* (and the origin it expects) in the
/// app's launch environment; the app reads the file itself and signs in once, without putting
/// either value into a text field. So no value passes through an XCTest action (`typeText` is
/// recorded in the result bundle) or the accessibility tree (element values are logged in test
/// diagnostics). It signs in only over https to a literal loopback IP, with TLS trusted only
/// through the devstack CA (`UATTrust`) and no proxy, and only as the devstack's synthetic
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
    /// Path of the devstack CA (DER) that UAT builds pin every TLS connection to.
    static let caCertKey = "VESTA_UAT_CA_CERT"
    /// The one-time run token scripts/uat.sh creates, and the 0600 handshake file that holds it.
    static let runTokenKey = "VESTA_UAT_RUN_TOKEN"
    static let handshakeFileKey = "VESTA_UAT_HANDSHAKE_FILE"
    /// Set by the test on its first launch only: clear any saved session and origin first.
    static let resetKey = "VESTA_UAT_RESET"

    /// Whether this launch comes from a scripts/uat.sh run: a well-formed run token (64 hex
    /// characters) in the launch environment that equals the `token=` line of the handshake file.
    static func handshakeIsValid(environment: [String: String], read: (String) -> String?) -> Bool {
        guard let token = environment[runTokenKey], token.count == 64,
              token.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let path = environment[handshakeFileKey], !path.isEmpty,
              let text = read(path) else { return false }
        return handshakeValue("token", in: text) == token
    }

    /// The value of a `key=value` line of the handshake file.
    static func handshakeValue(_ key: String, in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == key { return String(parts[1]) }
        }
        return nil
    }

    /// SHA-256 of the user name `~/uat/vesta-dev/seed_budget.py` seeds (`TEST_USER`); scripts/uat.sh
    /// checks the same digest.
    static let fixtureUserSHA256 = "64f6e176f2fa663110c0a452387227222a25c46c9d8814fb915c18243f79fdd3"

    struct Credentials: Equatable {
        let user: String
        let password: String
    }

    /// The credentials file to sign in with, or `nil` unless the runner asked for a UAT sign-in
    /// against exactly the app's active origin and that origin is pinned (`isPinnedLoopbackOrigin`).
    static func credentialsPath(environment: [String: String], activeOrigin: String) -> String? {
        guard let path = environment[credentialsFileKey], !path.isEmpty,
              let expected = environment[originKey].flatMap(URL.init(string:)),
              let active = URL(string: activeOrigin),
              isPinnedLoopbackOrigin(expected), isPinnedLoopbackOrigin(active),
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

    /// An https origin (no user info, path, query or fragment) whose host is a literal loopback
    /// IP (`isLoopbackIPLiteral`); the name `localhost` and plain http are refused.
    static func isPinnedLoopbackOrigin(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              let host = url.host else { return false }
        return isLoopbackIPLiteral(host)
    }

    /// A numeric IPv4 literal in 127.0.0.0/8 (four decimal octets, no leading zeros) or `::1`
    /// (brackets allowed). Names, including `localhost`, are refused.
    static func isLoopbackIPLiteral(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "::1" || host == "0:0:0:0:0:0:0:1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        let values = octets.compactMap { octet -> Int? in
            guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy({ $0.isASCII && $0.isNumber }),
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

    /// Formats `<tokenID>\t<token>\n` for the UAT `device-tokens` handoff file, or `nil` when
    /// either value is empty or contains whitespace/newlines.
    static func deviceTokenRecord(tokenID: String, token: String) -> String? {
        guard !tokenID.isEmpty, !tokenID.contains(where: \.isWhitespace),
              !token.isEmpty, !token.contains(where: \.isWhitespace) else { return nil }
        return "\(tokenID)\t\(token)\n"
    }
}

#if VESTA_UAT
extension UATSeam {
    @MainActor private static var consumed = false

    /// Runs before AppState exists (VestaApp.init). A UAT build launched outside scripts/uat.sh
    /// (no valid run token) stops here, before it could restore a session or contact any backend.
    /// The test's first launch also clears any saved session and origin.
    static func enforceHandshake() {
        let environment = ProcessInfo.processInfo.environment
        guard handshakeIsValid(environment: environment, read: { try? String(contentsOfFile: $0, encoding: .utf8) })
        else { fatalError("UAT build launched without the scripts/uat.sh run token (docs/UAT.md)") }
        guard environment[resetKey] == "1" else { return }
        if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
        for itemClass in [kSecClassGenericPassword, kSecClassInternetPassword] {
            SecItemDelete([kSecClass as String: itemClass] as CFDictionary)
        }
    }

    /// This launch's single UAT sign-in: returned at most once per process, so a failed
    /// attempt is not retried every time the sign-in form reappears.
    @MainActor
    static func takeCredentials(activeOrigin: String) -> Credentials? {
        // No pinned CA, no sign-in: credentials only travel over a devstack-pinned connection.
        guard !consumed, UATTrust.anchor != nil, let credentials = credentials(
            environment: ProcessInfo.processInfo.environment, activeOrigin: activeOrigin,
            read: { try? String(contentsOfFile: $0, encoding: .utf8) }) else { return nil }
        consumed = true
        return credentials
    }

    /// Appends a receipt device token (ID and bearer) this run was issued to `device-tokens`
    /// (mode 0600) next to the handshake file, in the wrapper's private temp dir. Nothing is
    /// logged; without a valid handshake nothing is written. The wrapper deletes the file on exit.
    static func recordDeviceToken(_ token: String, tokenID: String) {
        let environment = ProcessInfo.processInfo.environment
        let read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
        guard let record = deviceTokenRecord(tokenID: tokenID, token: token),
              handshakeIsValid(environment: environment, read: read),
              let handshake = environment[handshakeFileKey] else { return }
        let path = (handshake as NSString).deletingLastPathComponent + "/device-tokens"
        let manager = FileManager.default
        if !manager.fileExists(atPath: path) {
            guard manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
        }
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(record.utf8))
    }

    /// Synthetic receipt text the runner injects for "Paste text"; UAT builds never read the pasteboard.
    static var receiptTextFixture: String? {
        ProcessInfo.processInfo.environment[receiptTextKey].flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// UAT builds trust a TLS server only through the devstack CA named by `VESTA_UAT_CA_CERT`, and
/// only at a literal loopback IP. Every hestia URLSession delegate routes server-trust challenges
/// here (HTTPSession.swift, DevicePairingAPI.swift); anything else is cancelled.
enum UATTrust {
    static let anchor: SecCertificate? = {
        guard let path = ProcessInfo.processInfo.environment[UATSeam.caCertKey], !path.isEmpty,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return SecCertificateCreateWithData(nil, data as CFData)
    }()

    static func disposition(for challenge: URLAuthenticationChallenge)
        -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else { return nil }
        guard let anchor, let trust = challenge.protectionSpace.serverTrust,
              UATSeam.isLoopbackIPLiteral(challenge.protectionSpace.host),
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
#endif
