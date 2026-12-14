import Foundation

/// Cookie-free URL sessions for hestia.
///
/// hestia's `/api/login` always sets its httponly `hestia_session` cookie — even
/// for a native `bearer: true` login — and `URLSession.shared` would store it and
/// replay it next to our `Authorization` header. Vesta authenticates by bearer
/// only, so cookies are switched off entirely: nothing is stored, nothing is
/// sent, and hestia's "cookie and Authorization together" rejection can't trip.
/// Ephemeral also keeps responses (home state, receipts) out of the disk cache.
enum HTTPSession {
    static let shared = URLSession(configuration: configuration, delegate: HestiaRedirectDelegate(), delegateQueue: nil)
    /// Growing per-attempt timeouts for presence reports (6 + 1 + 7 + 2 + 10 = 26 s inside the 27 s wake budget),
    /// giving slow mobile links (6–9 s) progressively more room without overflowing a background wake.
    static let presenceReportTimeouts: [TimeInterval] = [6, 7, 10]
    static let presenceReportSessions: [URLSession] = presenceReportTimeouts.map {
        URLSession(
            configuration: presenceReportConfiguration(timeout: $0), delegate: HestiaRedirectDelegate(), delegateQueue: nil
        )
    }

    static func presenceReportTimeout(forAttempt attempt: Int) -> TimeInterval {
        presenceReportTimeouts[min(max(attempt, 0), presenceReportTimeouts.count - 1)]
    }

    static func presenceReportSession(for timeout: TimeInterval) -> URLSession {
        if let index = presenceReportTimeouts.firstIndex(where: { $0 >= timeout }) {
            return presenceReportSessions[index]
        }
        return presenceReportSessions[presenceReportSessions.count - 1]
    }
    // A feature probe stays on the public route and uses no HTTP credentials.
    static let featuresProbe = URLSession(
        configuration: featuresProbeConfiguration,
        delegate: UnauthenticatedAuthDelegate(nonTrustDisposition: .rejectProtectionSpace), delegateQueue: nil
    )
    // A redeem sends a single-use code in its body and must never replay it on redirect or challenge.
    static let qrRedeem = URLSession(
        configuration: featuresProbeConfiguration,
        delegate: UnauthenticatedAuthDelegate(nonTrustDisposition: .cancelAuthenticationChallenge), delegateQueue: nil
    )

    static var featuresProbeConfiguration: URLSessionConfiguration {
        let probeConfiguration = configuration
        probeConfiguration.urlCredentialStorage = nil
        probeConfiguration.httpAdditionalHeaders = ["Cache-Control": "no-store"]
        return probeConfiguration
    }

    static func presenceReportConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let reportConfiguration = configuration
        reportConfiguration.timeoutIntervalForRequest = timeout
        reportConfiguration.timeoutIntervalForResource = timeout
        return reportConfiguration
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        #if VESTA_UAT
        // UAT builds talk to the local devstack directly, never through a system proxy.
        configuration.connectionProxyDictionary = [:]
        #endif
        return configuration
    }
}

final class UnauthenticatedAuthDelegate: NSObject, URLSessionTaskDelegate {
    private let nonTrustDisposition: URLSession.AuthChallengeDisposition

    init(nonTrustDisposition: URLSession.AuthChallengeDisposition) {
        self.nonTrustDisposition = nonTrustDisposition
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        respond(to: challenge)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        respond(to: challenge)
    }

    private func respond(to challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        #if VESTA_UAT
        if let pinned = UATTrust.disposition(for: challenge) { return pinned }
        #endif
        return (disposition(for: challenge), nil)
    }

    private func disposition(for challenge: URLAuthenticationChallenge) -> URLSession.AuthChallengeDisposition {
        challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : nonTrustDisposition
    }
}

final class HestiaRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let original = task.originalRequest?.url, let target = request.url,
              let scheme = original.scheme?.lowercased(), let host = original.host?.lowercased(),
              scheme == target.scheme?.lowercased(), host == target.host?.lowercased()
        else { return nil }

        let defaultPort = scheme == "https" ? 443 : 80
        guard (original.port ?? defaultPort) == (target.port ?? defaultPort) else { return nil }

        // Budget routes use a scoped device credential (or must never be reached by
        // redirecting a session-authenticated request below the bearer middleware).
        guard !Self.isBudgetPath(original),
              !Self.isBudgetPath(target),
              task.currentRequest?.url.map(Self.isBudgetPath) != true,
              response.url.map(Self.isBudgetPath) != true
        else { return nil }
        return request
    }

    private static func isBudgetPath(_ url: URL) -> Bool {
        guard let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath,
              let decoded = rawPath.removingPercentEncoding
        else { return true }

        // Reject encoded slashes before or after decoding, and any backslash.
        if rawPath.range(of: "%2f", options: .caseInsensitive) != nil
            || decoded.range(of: "%2f", options: .caseInsensitive) != nil
            || decoded.contains("\\") {
            return true
        }

        var segments: [Substring] = []
        for segment in decoded.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." {
                continue
            } else if segment == ".." {
                if !segments.isEmpty { segments.removeLast() }
            } else {
                segments.append(segment)
            }
        }
        let normalized = "/" + segments.joined(separator: "/").lowercased()
        return normalized == "/api/budget" || normalized.hasPrefix("/api/budget/")
    }
}

#if VESTA_UAT
extension HestiaRedirectDelegate {
    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        UATTrust.disposition(for: challenge) ?? (.performDefaultHandling, nil)
    }
}
#endif
