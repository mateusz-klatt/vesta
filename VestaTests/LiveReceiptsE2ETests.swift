import Foundation
import os
import OpenAPIURLSession
import Security
import XCTest
@testable import Vesta

/// Opt-in live end-to-end check of receipts against a local dev hestia via
/// `device_exchange`: password login → device exchange → parse synthetic text →
/// confirm → delete → unpair/revoke → logout.
///
/// Skipped in `make test` and CI unless all three `TEST_RUNNER_VESTA_E2E_*`
/// inputs are supplied by `scripts/e2e-receipts.sh`.
@MainActor
final class LiveReceiptsE2ETests: XCTestCase {
    private static let baseURLKey = "VESTA_E2E_BASE_URL"
    private static let credentialsFileKey = "VESTA_E2E_CREDENTIALS_FILE"
    private static let caCertKey = "VESTA_E2E_CA_CERT"

    func testDeviceExchangeParseConfirmDeleteUnpairLogout() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let baseURLString = env[Self.baseURLKey], !baseURLString.isEmpty,
              let credentialsPath = env[Self.credentialsFileKey], !credentialsPath.isEmpty,
              let caCertPath = env[Self.caCertKey], !caCertPath.isEmpty else {
            throw XCTSkip("Set VESTA_E2E_BASE_URL, VESTA_E2E_CREDENTIALS_FILE, and VESTA_E2E_CA_CERT to run against a live devstack.")
        }

        let server = try XCTUnwrap(BackendURLStore.canonicalize(baseURLString), "E2E base URL must be a valid origin")
        guard UATSeam.isPinnedLoopbackOrigin(server) else {
            XCTFail("E2E base URL must be https to a literal loopback IP")
            return
        }

        let anchor = try loadCACertificate(atPath: caCertPath)
        let credentials = try loadCredentials(atPath: credentialsPath)

        let configuration = HTTPSession.featuresProbeConfiguration
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 15
        let pinnedSession = URLSession(
            configuration: configuration,
            delegate: PinnedDevstackSessionDelegate(anchor: anchor),
            delegateQueue: nil
        )

        let suiteName = "vesta.e2e.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let cleanup = E2ECleanup()
        cleanup.pinnedSession = pinnedSession
        cleanup.suiteName = suiteName

        // Teardown blocks execute LIFO: delete receipt -> unpair/revoke -> logout -> invalidate URLSession & defaults.
        addTeardownBlock {
            await cleanup.invalidateResources()
        }
        addTeardownBlock {
            await cleanup.logOutIfNeeded()
        }
        addTeardownBlock {
            await cleanup.unpairIfNeeded()
        }
        addTeardownBlock {
            await cleanup.deleteReceiptIfNeeded()
        }

        let urlStore = BackendURLStore(userDefaults: defaults)
        urlStore.saveOverride(server)
        let sessionStore = CredentialSessionStore(backendURLStore: urlStore, keychain: InMemorySessionKeychain())
        let tokenStore = MemoryDeviceTokenStore()
        let pairingAPI = GeneratedDevicePairingAPI(session: pinnedSession)
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { server })
        let transport = URLSessionTransport(configuration: .init(session: pinnedSession, httpBodyProcessingMode: .buffered))
        let api = APIClient(transport: transport, receiptPairing: pairing, sessionStore: sessionStore)
        let app = AppState(
            api: api,
            receiptPairing: pairing,
            sessionStore: sessionStore,
            redeemQRLogin: { _, _ in throw CancellationError() },
            events: { _ in AsyncStream { $0.finish() } },
            eventRetryDelay: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        cleanup.api = api
        cleanup.pairing = pairing
        cleanup.tokenStore = tokenStore
        cleanup.app = app
        cleanup.sessionStore = sessionStore

        // 1. Session login with the fixture credentials.
        await app.login(user: credentials.user, password: credentials.password)
        XCTAssertEqual(app.phase, .ready, "session login must reach ready phase")
        let session = try XCTUnwrap(sessionStore.currentSnapshot(), "session must be stored after login")
        cleanup.fallbackSession = session
        let features = try XCTUnwrap(app.serverFeatures, "server features must be probed during login")
        XCTAssertTrue(features.supports(.deviceExchange), "devstack must advertise device_exchange")
        let capabilities = try XCTUnwrap(app.capabilities, "capabilities must be loaded during login")
        XCTAssertTrue(capabilities.canUseReceipts, "fixture account must have receipt access")

        // 2. device_exchange -> receipt device token in the memory token store.
        if tokenStore.load() == nil {
            try await app.pairReceiptsByExchange()
        }
        XCTAssertEqual(pairing.status, .paired)
        let storedToken = try XCTUnwrap(tokenStore.load(), "device_exchange must store a device token")
        XCTAssertEqual(storedToken.provenance, .exchanged)
        XCTAssertTrue(OriginMatcher.matches(storedToken.server, server))
        XCTAssertFalse(storedToken.credential.token.isEmpty)
        XCTAssertFalse(storedToken.credential.tokenID.isEmpty)
        XCTAssertTrue(storedToken.issuedPermissions?.contains(Permission.budgetReceiptsAdd.rawValue) == true)

        // 3. Parse a synthetic receipt text (reusing the PAN-redaction check).
        let receipts = try XCTUnwrap(app.receiptsAPI, "receiptsAPI must be available after pairing")
        let text = """
        SKLEP TESTOWY E2E
        PARAGON FISKALNY
        WODA 1 x 2,50 2,50 A
        SUMA PLN 2,50
        KARTA PŁATNICZA 2,50
        NR KARTY: ************1111
        """
        let prepared = try ReceiptText.prepare(PANRedactor.redact(text))
        XCTAssertFalse(prepared.contains("1111"), "the masked PAN tail must not leave the phone")
        let parsed = try await receipts.parseReceiptText(prepared, source: .paste)
        XCTAssertFalse(parsed.receiptId.isEmpty)
        cleanup.receipt = (id: parsed.receiptId, version: parsed.version)

        // 4. Confirm the draft (unlinked so no seed bank transaction is altered).
        var form = ReceiptForm(draft: parsed.draft, candidates: parsed.candidates)
        if form.day == nil {
            form.day = ReceiptDay(date: Date())
        }
        form.candidate = nil
        let confirmRequest = try XCTUnwrap(
            form.request(receiptID: parsed.receiptId, version: parsed.version, candidates: parsed.candidates),
            "parsed synthetic receipt must produce a valid confirm request"
        )
        let confirmed = try await receipts.confirmReceipt(confirmRequest)
        cleanup.receipt = (id: confirmed.summary.receiptId, version: confirmed.summary.version)
        XCTAssertEqual(confirmed.summary.receiptId, parsed.receiptId)
        XCTAssertEqual(confirmed.summary.status, .confirmed)
        XCTAssertGreaterThan(confirmed.summary.version, parsed.version)

        // 5. Delete the confirmed receipt so nothing persists.
        try await receipts.deleteReceipt(id: confirmed.summary.receiptId, expectedVersion: confirmed.summary.version)
        cleanup.receipt = nil

        // 6. Unpair and verify the server revoked the device token (no pending revocations).
        try await pairing.unpair()
        XCTAssertEqual(pairing.status, .notPaired)
        XCTAssertTrue(tokenStore.load() == nil, "active device token must be cleared after unpair")
        XCTAssertTrue(tokenStore.loadPendingRevocations().isEmpty, "revoke must have succeeded on the server")
        XCTAssertNil(pairing.revocationNotice)

        let probeStore = MemoryDeviceTokenStore(storedToken)
        let probePairing = ReceiptPairing(api: pairingAPI, store: probeStore, serverURL: { server })
        probePairing.bindSessionStore(sessionStore)
        probePairing.setServerFeatures(features, capabilities: capabilities)
        let probeScope = ReceiptSessionScope(
            origin: server, actor: session.actor, ownerKey: storedToken.ownerKey, credential: storedToken.credential
        )
        let probeAPI = APIClient(transport: transport, receiptPairing: probePairing, sessionStore: sessionStore)
        do {
            _ = try await probeAPI.parseReceiptText(prepared, source: .paste, scope: probeScope)
            XCTFail("Revoked device token must be rejected by the server")
        } catch let error as ReceiptError {
            XCTAssertEqual(error, .revokedDeviceToken)
        }

        // 7. Log out the session and verify the server revoked the session bearer.
        let signedOut = await app.signOut()
        XCTAssertTrue(signedOut)
        cleanup.fallbackSession = nil
        XCTAssertEqual(app.phase, .needsAuth)
        XCTAssertTrue(sessionStore.currentSnapshot() == nil, "session must be cleared after logout")

        do {
            _ = try await api.verifyLegacySession(session, features: features)
            XCTFail("Logged-out session bearer must be rejected by the server")
        } catch let error as APIError {
            XCTAssertEqual(error, .unauthorized)
        }
    }

    private func loadCACertificate(atPath path: String) throws -> SecCertificate {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let data = FileManager.default.contents(atPath: path),
              let anchor = SecCertificateCreateWithData(nil, data as CFData) else {
            throw E2EFixtureError.invalidCACertificate
        }
        return anchor
    }

    private func loadCredentials(atPath path: String) throws -> UATSeam.Credentials {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let text = try? String(contentsOfFile: path, encoding: .utf8),
              let parsed = UATSeam.parse(text) else {
            throw E2EFixtureError.invalidCredentialsFile
        }
        return parsed
    }
}

private enum E2EFixtureError: Error {
    case invalidCACertificate
    case invalidCredentialsFile
}

@MainActor
private final class E2ECleanup {
    var api: APIClient?
    var pairing: ReceiptPairing?
    var tokenStore: MemoryDeviceTokenStore?
    var app: AppState?
    var sessionStore: CredentialSessionStore?
    var pinnedSession: URLSession?
    var suiteName: String?
    var receipt: (id: String, version: Int)?
    var fallbackSession: BoundSession?

    func deleteReceiptIfNeeded() async {
        guard let receipt, let api else { return }
        self.receipt = nil
        try? await api.deleteReceipt(id: receipt.id, expectedVersion: receipt.version)
    }

    func unpairIfNeeded() async {
        guard let pairing, let tokenStore else { return }
        if tokenStore.load() != nil {
            try? await pairing.unpair()
        }
        for pending in tokenStore.loadPendingRevocations() {
            try? await pairing.revokeDetached(pending)
        }
    }

    func logOutIfNeeded() async {
        if let app, sessionStore?.currentSnapshot() != nil {
            fallbackSession = nil
            _ = await app.signOut()
            return
        }
        if let session = fallbackSession, let api {
            fallbackSession = nil
            await api.remoteLogout(token: session.token, origin: session.origin)
        }
    }

    func invalidateResources() {
        pinnedSession?.invalidateAndCancel()
        pinnedSession = nil
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            self.suiteName = nil
        }
    }
}

private final class InMemorySessionKeychain: SessionKeychain, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[SessionKeychainAccount: Data]>(initialState: [:])

    func read(_ account: SessionKeychainAccount) throws -> Data? {
        lock.withLock { $0[account] }
    }

    func write(_ data: Data, to account: SessionKeychainAccount) throws {
        lock.withLock { $0[account] = data }
    }

    func delete(_ account: SessionKeychainAccount) throws {
        lock.withLock { _ = $0.removeValue(forKey: account) }
    }
}

/// Pins TLS server trust to the devstack CA at a literal loopback IP, blocks redirects,
/// and cancels any non-server-trust authentication challenge.
private final class PinnedDevstackSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let anchor: SecCertificate

    init(anchor: SecCertificate) { self.anchor = anchor }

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
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              UATSeam.isLoopbackIPLiteral(challenge.protectionSpace.host),
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}
