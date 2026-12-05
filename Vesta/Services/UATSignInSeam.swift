#if DEBUG
import Foundation

/// Debug-only sign-in for the opt-in UAT flow (`make uat`, docs/UAT.md).
///
/// The UI test passes only the credentials file's *path* in the app's launch
/// environment; the app reads the file itself and signs in once, without
/// putting either value into a text field. So no value passes through an XCTest
/// action (`typeText` is recorded in the result bundle) or the accessibility
/// tree (element values are logged in test diagnostics). Compiled out of
/// Release builds (TestFlight, App Store).
enum UATSignInSeam {
    static let environmentKey = "VESTA_UAT_CREDENTIALS_FILE"

    @MainActor private static var consumed = false

    /// The credentials for this launch's single UAT sign-in: returned at most once per
    /// process, so a failed attempt is not retried every time the sign-in form reappears.
    @MainActor
    static func takeCredentials(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) -> Credentials? {
        guard !consumed, let credentials = credentials(environment: environment, read: read) else { return nil }
        consumed = true
        return credentials
    }

    struct Credentials: Equatable {
        let user: String
        let password: String
    }

    /// The credentials for this launch, or `nil` when the UAT runner did not ask for one
    /// or the file is missing or incomplete.
    static func credentials(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) -> Credentials? {
        guard let path = environment[environmentKey], !path.isEmpty, let text = read(path) else { return nil }
        return parse(text)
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
#endif
