import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
@testable import Vesta

private let poOrigin = URL(string: "https://hestia.example")!
private let poOwnerKey = String(repeating: "p", count: 43)
private let poForeignOwnerKey = String(repeating: "f", count: 43)
private let poHome = HomeLocation(latitude: 10.5, longitude: 20.25)

private actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor POFeaturesTransport: ClientTransport {
    let status: Int
    let body: String?
    let error: (any Error)?
    private(set) var lastVersion: String?

    init(status: Int = 200, body: String? = nil, error: (any Error)? = nil) {
        self.status = status
        self.body = body
        self.error = error
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL,
              operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        lastVersion = request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!]
        if let error { throw error }
        var response = HTTPResponse(status: .init(code: status))
        guard let body = self.body else { return (response, nil) }
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(body))
    }
}

private actor POHestiaAPI: HestiaAPI {
    private var featuresResult: Result<ServerFeatures, any Error>
    private var capabilitiesResult: Result<Capabilities, any Error>
    private var presenceOnlyProbeResult: PresenceOnlyExchangeSupport?
    private var renewalRetryProbeResult = false
    private(set) var presenceOnlyProbeCount = 0
    private(set) var renewalRetryProbeCount = 0
    private var holdPresenceOnlyProbe = false
    private var probeEntered = AsyncSignal()
    private var probeGate: CheckedContinuation<Void, Never>?

    init(features: ServerFeatures, capabilities: Capabilities,
         presenceOnlySupport: PresenceOnlyExchangeSupport? = .init(supported: true, renewalRetry: true)) {
        featuresResult = .success(features)
        capabilitiesResult = .success(capabilities)
        presenceOnlyProbeResult = presenceOnlySupport
    }

    func setFeatures(_ features: ServerFeatures) { featuresResult = .success(features) }
    func setCapabilities(_ capabilities: Capabilities) { capabilitiesResult = .success(capabilities) }
    func setPresenceOnlySupport(_ support: PresenceOnlyExchangeSupport?) { presenceOnlyProbeResult = support }
    func setRenewalRetrySupport(_ supported: Bool) { renewalRetryProbeResult = supported }

    func armPresenceOnlyProbeGate() {
        holdPresenceOnlyProbe = true
        probeEntered = AsyncSignal()
    }

    func waitForPresenceOnlyProbe() async {
        await probeEntered.wait()
    }

    func releasePresenceOnlyProbe() {
        holdPresenceOnlyProbe = false
        probeGate?.resume()
        probeGate = nil
    }

    func whoami() async throws -> Components.Schemas.WhoAmI {
        .init(role: "viewer", user: "member")
    }

    func probeFeatures(on origin: URL) async throws -> ServerFeatures {
        try featuresResult.get()
    }

    func capabilities(on origin: URL, features: ServerFeatures) async throws -> Capabilities {
        try capabilitiesResult.get()
    }

    func probeAlarmAccess(on origin: URL) async throws -> AlarmAccessCheck? { nil }

    func probeDeviceTokenRenewalRetry(on origin: URL) async -> Bool {
        renewalRetryProbeCount += 1
        return renewalRetryProbeResult
    }

    func probePresenceOnlyDeviceExchange(on origin: URL) async -> PresenceOnlyExchangeSupport? {
        presenceOnlyProbeCount += 1
        if holdPresenceOnlyProbe {
            await probeEntered.signal()
            await withCheckedContinuation { probeGate = $0 }
        }
        return presenceOnlyProbeResult
    }

    func verifyLegacySession(_ session: BoundSession, features: ServerFeatures) async throws -> Capabilities {
        try capabilitiesResult.get()
    }

    func discovery() async throws -> Components.Schemas.Discovery {
        throw APIError.http(404)
    }

    @discardableResult
    func login(user: String, password: String, on origin: URL) async throws -> Components.Schemas.LoginSuccess {
        .init(ok: true, token: "v2.synthetic.session.\(user)", user: user)
    }

    @discardableResult
    func remoteLogout(token: String, origin: URL) async -> LogoutOutcome { .completed }

    func setSwitch(node: Int, on: Bool, endpoint: Int?) async throws {}
    func setCover(node: Int, value: Int) async throws {}
    func scene(_ op: Components.Schemas.SceneRequest.OpPayload, value: Int?) async throws {}
    func setThermostat(node: Int, celsius: Int) async throws {}
    func setThermostatPower(node: Int, on: Bool) async throws {}
    func sendIR(file: String, button: String) async throws {}
}

private actor POPairingAPI: DevicePairingAPI {
    struct ExchangeCall: Equatable, Sendable {
        let actor: String?
        let priorToken: String?
        let presenceOptIn: Bool
        let contractVersion: String?
    }

    private(set) var exchangeCalls: [ExchangeCall] = []
    private(set) var revokedTokens: [String] = []
    private var replies: [Result<ExchangedDeviceToken, DeviceExchangeError>] = []
    private var revokeError: (any Error)?
    private var holdNextExchange = false
    private var exchangeEntered = AsyncSignal()
    private var exchangeGate: CheckedContinuation<Void, Never>?
    private var exchangeFinished = AsyncSignal()
    private var revokeFinished = AsyncSignal()

    func enqueue(_ results: [Result<ExchangedDeviceToken, DeviceExchangeError>]) {
        replies.append(contentsOf: results)
    }

    func setRevokeError(_ error: (any Error)?) {
        revokeError = error
    }

    func armExchangeGate() {
        holdNextExchange = true
        exchangeEntered = AsyncSignal()
    }

    func waitForExchange() async {
        await exchangeEntered.wait()
    }

    func releaseExchange() {
        holdNextExchange = false
        exchangeGate?.resume()
        exchangeGate = nil
    }

    func resetExchangeFinished() { exchangeFinished = AsyncSignal() }
    func waitForExchangeFinished() async { await exchangeFinished.wait() }
    func resetRevokeFinished() { revokeFinished = AsyncSignal() }
    func waitForRevokeFinished() async { await revokeFinished.wait() }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken,
                           presenceOptIn: false, contractVersion: nil)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken,
                           presenceOptIn: presenceOptIn, contractVersion: nil)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool, contractVersion: String?) async throws -> ExchangedDeviceToken {
        exchangeCalls.append(.init(actor: session.actor, priorToken: priorToken?.token,
                                   presenceOptIn: presenceOptIn, contractVersion: contractVersion))
        if holdNextExchange {
            await exchangeEntered.signal()
            await withCheckedContinuation { exchangeGate = $0 }
        }
        let result: Result<ExchangedDeviceToken, DeviceExchangeError>
        if replies.isEmpty {
            result = .success(PresenceOnlyPairingTests.exchangedToken(
                "hdt1.synthetic-auto-\(exchangeCalls.count)",
                tokenID: "slot-\(exchangeCalls.count)",
                actor: session.actor ?? "member"
            ))
        } else {
            result = replies.removeFirst()
        }
        await exchangeFinished.signal()
        return try result.get()
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {
        revokedTokens.append(token.token)
        let error = revokeError
        await revokeFinished.signal()
        if let error { throw error }
    }
}

@MainActor
private final class ObservingTokenStore: DeviceTokenStoring {
    let base: MemoryDeviceTokenStore
    private(set) var savedSignal = AsyncSignal()
    private(set) var clearedSignal = AsyncSignal()
    private(set) var pendingAddedSignal = AsyncSignal()
    private(set) var pendingClearedSignal = AsyncSignal()

    init(_ token: StoredReceiptDeviceToken? = nil) {
        base = MemoryDeviceTokenStore(token)
    }

    func resetSignals() {
        savedSignal = AsyncSignal()
        clearedSignal = AsyncSignal()
        pendingAddedSignal = AsyncSignal()
        pendingClearedSignal = AsyncSignal()
    }

    func load() throws -> StoredReceiptDeviceToken? { try base.load() }
    func save(_ token: StoredReceiptDeviceToken) throws {
        try base.save(token)
        let signal = savedSignal
        Task { await signal.signal() }
    }
    func clear() throws {
        try base.clear()
        let signal = clearedSignal
        Task { await signal.signal() }
    }
    func loadPendingRevocations() throws -> [StoredReceiptDeviceToken] { base.loadPendingRevocations() }
    func savePendingRevocations(_ tokens: [StoredReceiptDeviceToken]) throws {
        let wasEmpty = base.pending.isEmpty
        try base.savePendingRevocations(tokens)
        if !tokens.isEmpty {
            let signal = pendingAddedSignal
            Task { await signal.signal() }
        } else if !wasEmpty {
            let signal = pendingClearedSignal
            Task { await signal.signal() }
        }
    }
    func hasPendingRevocationOverflow() throws -> Bool { base.hasPendingRevocationOverflow() }
    func markPendingRevocationOverflow() throws { base.markPendingRevocationOverflow() }
    func loadRotationJournal() throws -> [RotationJournalRecord] { base.loadRotationJournal() }
    func saveRotationJournal(_ records: [RotationJournalRecord]) throws { try base.saveRotationJournal(records) }
    func loadRollbackQuarantine() throws -> [StoredReceiptDeviceToken] { base.loadRollbackQuarantine() }
    func saveRollbackQuarantine(_ tokens: [StoredReceiptDeviceToken]) throws { base.saveRollbackQuarantine(tokens) }
    func loadUntrustedExchangeTokens() throws -> [StoredReceiptDeviceToken] { base.loadUntrustedExchangeTokens() }
    func saveUntrustedExchangeTokens(_ tokens: [StoredReceiptDeviceToken]) throws { base.saveUntrustedExchangeTokens(tokens) }
    func loadDeviceExchangeLimits() throws -> [DeviceExchangeLimit] { base.loadDeviceExchangeLimits() }
    func saveDeviceExchangeLimits(_ limits: [DeviceExchangeLimit]) throws { base.saveDeviceExchangeLimits(limits) }
}

private actor POReportingAPI: PresenceReportingAPI {
    private(set) var calls: [(state: ReportedPresence, target: PresenceReportTarget)] = []
    private var reported = AsyncSignal()

    func resetSignal() { reported = AsyncSignal() }
    func waitForReport() async { await reported.wait() }

    func reportPresence(
        _ state: ReportedPresence, to target: PresenceReportTarget, timeout: TimeInterval
    ) async throws -> AlarmPresenceResultWire {
        calls.append((state, target))
        await reported.signal()
        return AlarmPresenceResultWire(ok: true, deviceId: target.credential.tokenID,
                                       state: state == .away ? .away : .home,
                                       reportedAt: 100, effectiveArmed: false)
    }
}

private actor POWithdrawingAPI: PresenceWithdrawingAPI {
    private(set) var count = 0

    func withdrawPresence(from target: PresenceReportTarget) async throws -> PresenceWithdrawalResult {
        count += 1
        return PresenceWithdrawalResult(ok: true, withdrawn: true, tokenRevoked: true, issuedPermissions: [])
    }
}

@MainActor
private final class POLocation: PresenceLocationProviding {
    var authorization: PresenceLocationAuthorization = .always
    var monitoredHome: HomeLocation? = poHome
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?

    func requestWhenInUse() {}
    func requestAlways() {}
    func currentLocation() async throws -> HomeLocation { poHome }
    func startMonitoring(home: HomeLocation, radius: Double) { monitoredHome = home }
    func stopMonitoring() { monitoredHome = nil }
    func requestState() {}
}

@MainActor
private final class POScheduler: PresenceRefreshScheduling {
    func schedule(retryInterval: TimeInterval?) {}
    func cancel() {}
}

@MainActor
final class PresenceOnlyPairingTests: XCTestCase {
    private static let baseNoBudgetFeatures = ServerFeatures(
        authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false
    )
    private static let baseWithExchangeFeatures = ServerFeatures(
        authContract: 2, features: [.capabilities, .deviceExchange, .budgetNativeRead], qrOrigin: nil, isLegacy: false
    )
    private static let presenceOnlyCapabilities = Capabilities(
        user: "member", installation: [.presenceReport]
    )
    private static let receiptsOnlyCapabilities = Capabilities(
        user: "member",
        installation: [.presenceReport],
        delegatedReceipts: .init(permissions: [.budgetReceiptsAdd], canUse: true)
    )
    private static let ownBudgetCapabilities = Capabilities(
        user: "member",
        installation: [.presenceReport],
        ownBudget: .init(permissions: [.budgetView], canView: true, canUseReceipts: false, canManageDevices: false)
    )
    private static let delegatedBudgetCapabilities = Capabilities(
        user: "member",
        installation: [.presenceReport],
        delegatedBudget: .init(permissions: [.budgetView], canView: true, canUseReceipts: false)
    )

    static func exchangedToken(
        _ token: String,
        tokenID: String = "slot-1",
        actor: String = "member",
        owner: String? = nil,
        ownerKey: String = poOwnerKey,
        scope: Components.Schemas.AuthDeviceTokenResult.ScopePayload = .receipts,
        permissions: [String] = [Permission.presenceReport.rawValue]
    ) -> ExchangedDeviceToken {
        ExchangedDeviceToken(
            credential: ReceiptDeviceToken(token: token, tokenID: tokenID, expiresAt: .string("2027-06-01T00:00:00Z")),
            scope: scope,
            actor: actor,
            owner: owner ?? actor,
            ownerKey: ownerKey,
            issuedPermissions: permissions
        )
    }

    static func storedToken(
        _ token: String,
        tokenID: String = "slot-1",
        actor: String = "member",
        owner: String? = nil,
        ownerKey: String = poOwnerKey,
        scope: Components.Schemas.AuthDeviceTokenResult.ScopePayload = .receipts,
        permissions: [String] = [Permission.presenceReport.rawValue],
        retired: Bool? = nil,
        renewalPrior: StoredDeviceRenewalPrior? = nil
    ) -> StoredReceiptDeviceToken {
        StoredReceiptDeviceToken(
            server: poOrigin,
            provenance: .exchanged,
            actor: actor,
            owner: owner ?? actor,
            ownerKey: ownerKey,
            issuedPermissions: permissions,
            lastUsableCeiling: [],
            deviceScope: scope,
            retired: retired,
            renewalPrior: renewalPrior,
            credential: ReceiptDeviceToken(token: token, tokenID: tokenID, expiresAt: .string("2027-06-01T00:00:00Z"))
        )
    }

    private struct Harness {
        let app: AppState
        let session: CredentialSessionStore
        let tokens: ObservingTokenStore
        let api: POHestiaAPI
        let pairingAPI: POPairingAPI
        let pairing: ReceiptPairing
        let reporterAPI: POReportingAPI
        let withdrawingAPI: POWithdrawingAPI
        let presenceStore: MemoryPresenceHomeStore
        let location: POLocation
    }

    private func makeHarness(
        actor: String = "member",
        features: ServerFeatures = baseNoBudgetFeatures,
        capabilities: Capabilities = presenceOnlyCapabilities,
        presenceOnlySupport: PresenceOnlyExchangeSupport? = .init(supported: true, renewalRetry: true),
        token: StoredReceiptDeviceToken? = nil,
        enabled: Bool = false,
        withHome: Bool = true,
        connect: Bool = true
    ) async throws -> Harness {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence-only.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: poOrigin, actor: actor, token: "v2.synthetic.session.\(actor)")
        let tokens = ObservingTokenStore(token)
        let pairingAPI = POPairingAPI()
        let pairing = ReceiptPairing(api: pairingAPI, store: tokens, serverURL: { poOrigin })
        let api = POHestiaAPI(features: features, capabilities: capabilities, presenceOnlySupport: presenceOnlySupport)
        let reporterAPI = POReportingAPI()
        let withdrawingAPI = POWithdrawingAPI()
        let presenceStore = MemoryPresenceHomeStore()
        presenceStore.isEnabled = enabled
        if enabled, withHome { try presenceStore.saveHome(poHome) }
        let location = POLocation()
        let presence = PresenceReporter(api: reporterAPI, location: location, store: presenceStore,
                                        scheduler: POScheduler(), backgroundTasks: FakeBackgroundTasks())
        let app = AppState(
            api: api, receiptPairing: pairing, sessionStore: session,
            events: { _ in AsyncStream { $0.finish() } },
            presence: presence,
            presenceWithdrawalAPI: withdrawingAPI
        )
        if connect { await app.connect() }
        return Harness(app: app, session: session, tokens: tokens, api: api, pairingAPI: pairingAPI,
                       pairing: pairing, reporterAPI: reporterAPI, withdrawingAPI: withdrawingAPI,
                       presenceStore: presenceStore, location: location)
    }

    func testProbePresenceOnlyDeviceExchangeStrictFlagAndRenewalRetry() async {
        let cases: [(Int, String?, (any Error)?, PresenceOnlyExchangeSupport?)] = [
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":true,"device_token_renewal_retry":true}"#, nil, .init(supported: true, renewalRetry: true)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":true,"device_token_renewal_retry":false}"#, nil, .init(supported: true, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":true}"#, nil, .init(supported: true, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":true,"device_token_renewal_retry":"true"}"#, nil, .init(supported: true, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":false,"device_token_renewal_retry":true}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":"true"}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":1}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":null}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":{}}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":2,"features":["capabilities"],"qr_origin":null,"device_token_presence_only":true}"#, nil, .init(supported: false, renewalRetry: false)),
            (200, #"{"auth_contract":1,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_presence_only":true}"#, nil, .init(supported: false, renewalRetry: false)),
            (404, nil, nil, .init(supported: false, renewalRetry: false)),
            (401, nil, nil, .init(supported: false, renewalRetry: false)),
            (503, nil, nil, nil),
            (200, nil, URLError(.notConnectedToInternet), nil),
        ]
        for (status, body, error, expected) in cases {
            let transport = POFeaturesTransport(status: status, body: body, error: error)
            let client = APIClient(transport: transport)
            let actual = await client.probePresenceOnlyDeviceExchange(on: poOrigin)
            let version = await transport.lastVersion
            XCTAssertEqual(version, PresenceOnlyExchangeContract.version)
            XCTAssertEqual(actual, expected, "body=\(String(describing: body)) status=\(status)")
        }
    }

    func testPresenceOnlyPairReportAndSettingsCopy() async throws {
        let h = try await makeHarness(enabled: false)
        XCTAssertEqual(h.app.phase, .ready)
        XCTAssertTrue(h.app.showsPresenceSettings)
        XCTAssertFalse(h.app.showsDevicePairingSettings, "Hidden until the person turns reporting on")
        XCTAssertNil(h.app.receiptsAPI)
        XCTAssertNil(h.app.budgetAPI)
        XCTAssertNil(h.app.budgetPairingNotice)
        XCTAssertFalse(h.app.canCaptureReceipt)
        XCTAssertEqual(h.app.pairingSectionTitle.key, "Away alarm")
        XCTAssertNil(UnpairConfirmation.message(includesBudget: false, includesReceipts: false))

        let initialCalls = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(initialCalls.isEmpty)

        h.tokens.resetSignals()
        h.app.setPresenceEnabled(true)
        XCTAssertTrue(h.app.showsDevicePairingSettings)
        let beforeHome = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(beforeHome.isEmpty, "Must not pair until Home is set and Always is granted")

        await h.app.setPresenceHome()
        await h.tokens.savedSignal.wait()
        XCTAssertTrue(h.app.showsDevicePairingSettings)
        XCTAssertTrue(h.app.hasBoundDeviceForSettings)
        XCTAssertEqual(h.app.pairingSectionTitle.key, "Away alarm")

        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls, [.init(actor: "member", priorToken: nil, presenceOptIn: true,
                                     contractVersion: PresenceOnlyExchangeContract.version)])
        let saved = try XCTUnwrap(h.tokens.base.load())
        XCTAssertEqual(saved.actor, "member")
        XCTAssertEqual(saved.owner, "member")
        XCTAssertEqual(saved.deviceScope, .receipts)
        XCTAssertEqual(saved.issuedPermissions, [Permission.presenceReport.rawValue])

        await h.reporterAPI.resetSignal()
        h.app.presence.handle(.exited)
        await h.reporterAPI.waitForReport()
        let reports = await h.reporterAPI.calls
        XCTAssertEqual(reports.map(\.state), [.away])
        XCTAssertEqual(reports.first?.target.credential, saved.credential)
    }

    func testPresenceOnlyLiveRotationKeepsTokenIDAndSends0133() async throws {
        let initial = Self.storedToken("hdt1.synthetic-live-1", tokenID: "slot-live")
        let h = try await makeHarness(token: initial, enabled: true)
        await h.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-live-2", tokenID: "slot-live")),
        ])
        let rotated = try await h.app.pairReceiptsByExchange()
        XCTAssertTrue(rotated)
        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls, [.init(actor: "member", priorToken: "hdt1.synthetic-live-1",
                                     presenceOptIn: true, contractVersion: PresenceOnlyExchangeContract.version)])
        XCTAssertEqual(h.tokens.base.load()?.credential.token, "hdt1.synthetic-live-2")
        XCTAssertEqual(h.tokens.base.load()?.credential.tokenID, "slot-live")
    }

    func testPresenceOnlyRenewalUses0133Not0126AndRetriesLostAnswer() async throws {
        let old = Self.storedToken("hdt1.synthetic-old", tokenID: "slot-old", retired: true)
        let h = try await makeHarness(token: old, enabled: true, connect: false)
        await h.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")),
            .success(Self.exchangedToken("hdt1.synthetic-new", tokenID: "slot-new")),
        ])

        await h.app.connect()
        let firstCalls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(firstCalls, [.init(actor: "member", priorToken: "hdt1.synthetic-old",
                                          presenceOptIn: true, contractVersion: PresenceOnlyExchangeContract.version)])
        let renewal0126 = await h.api.renewalRetryProbeCount
        XCTAssertEqual(renewal0126, 0, "Presence-only accounts must read renewal retry from 0.133.0")
        XCTAssertEqual(h.tokens.base.load()?.retired, true)

        h.tokens.resetSignals()
        h.app.enterForeground()
        await h.tokens.savedSignal.wait()
        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls, [
            .init(actor: "member", priorToken: "hdt1.synthetic-old", presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-old", presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
        ])
        XCTAssertEqual(h.tokens.base.load()?.credential.token, "hdt1.synthetic-new")
        XCTAssertEqual(h.tokens.base.load()?.credential.tokenID, "slot-new")
        XCTAssertEqual(h.tokens.base.load()?.renewalPrior?.credential.token, "hdt1.synthetic-old")
    }

    func testPresenceOnlyOptOutRevokesDirectlyWithoutPresenceOptInFalse() async throws {
        let live = Self.storedToken("hdt1.synthetic-live", tokenID: "slot-live")
        let h = try await makeHarness(token: live, enabled: true)

        h.tokens.resetSignals()
        await h.pairingAPI.resetRevokeFinished()
        h.app.setPresenceEnabled(false)
        await h.tokens.clearedSignal.wait()
        await h.pairingAPI.waitForRevokeFinished()

        XCTAssertFalse(h.app.presence.isEnabled)
        XCTAssertNil(h.tokens.base.load())
        let revoked = await h.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, ["hdt1.synthetic-live"])
        let exchanges = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(exchanges.isEmpty, "Never send presence_opt_in: false for presence-only accounts")
        let withdraws = await h.withdrawingAPI.count
        XCTAssertEqual(withdraws, 0)
    }

    func testPresenceOnlyOptOutOfflineQueuesRevocationAndRetriesOnForeground() async throws {
        let live = Self.storedToken("hdt1.synthetic-offline", tokenID: "slot-off")
        let h = try await makeHarness(token: live, enabled: true)
        await h.pairingAPI.setRevokeError(URLError(.notConnectedToInternet))

        h.tokens.resetSignals()
        await h.pairingAPI.resetRevokeFinished()
        h.app.setPresenceEnabled(false)
        await h.tokens.pendingAddedSignal.wait()

        XCTAssertNil(h.tokens.base.load())
        XCTAssertEqual(h.tokens.base.pending.map(\.credential.token), ["hdt1.synthetic-offline"])
        XCTAssertNotNil(h.app.receiptPairing.revocationNotice)

        await h.pairingAPI.setRevokeError(nil)
        h.tokens.resetSignals()
        await h.pairingAPI.resetRevokeFinished()
        h.app.enterForeground()
        await h.tokens.pendingClearedSignal.wait()

        XCTAssertTrue(h.tokens.base.pending.isEmpty)
        XCTAssertNil(h.app.receiptPairing.revocationNotice)
        let revoked = await h.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, ["hdt1.synthetic-offline", "hdt1.synthetic-offline"])
    }

    func testPresenceOnlyOptOutWithEndedTokenClearsWithoutRenewalOr403() async throws {
        let ended = Self.storedToken("hdt1.synthetic-ended", tokenID: "slot-ended", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([.failure(.http(status: 503, code: "auth_unavailable"))])
        await h.app.connect()
        XCTAssertEqual(h.app.receiptPairing.status, .pairAgain)
        let countBefore = await h.pairingAPI.exchangeCalls.count

        h.app.setPresenceEnabled(false)
        XCTAssertFalse(h.app.presence.isEnabled)
        XCTAssertNil(h.tokens.base.load())
        XCTAssertFalse(h.app.receiptPairing.hasPendingRetiredRenewal(for: h.session.currentSnapshot()))
        XCTAssertEqual(h.app.receiptPairing.status, .notPaired)

        await h.app.refresh()
        let countAfter = await h.pairingAPI.exchangeCalls.count
        XCTAssertEqual(countAfter, countBefore, "Ended token cleared on opt-out must never renew or loop on 403")
    }

    func testOlderServerHidesToggleAndNeverSends0133() async throws {
        let h = try await makeHarness(
            features: Self.baseWithExchangeFeatures,
            presenceOnlySupport: .init(supported: false, renewalRetry: false),
            enabled: false
        )
        XCTAssertFalse(h.app.showsPresenceSettings)
        XCTAssertFalse(h.app.showsDevicePairingSettings)
        let paired = try await h.app.pairReceiptsByExchange()
        XCTAssertFalse(paired)
        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testTransientProbeFailurePreservesOptInAndToken() async throws {
        // Steady-state refresh failure after a confirmed 0.133.0 probe keeps reporting active.
        let steadyToken = Self.storedToken("hdt1.synthetic-steady", tokenID: "slot-steady")
        let steady = try await makeHarness(token: steadyToken, enabled: true)
        await steady.api.setPresenceOnlySupport(nil)
        await steady.app.refresh()
        XCTAssertTrue(steady.app.showsPresenceSettings)
        XCTAssertTrue(steady.app.presence.isEnabled)
        XCTAssertEqual(steady.tokens.base.load()?.credential.token, "hdt1.synthetic-steady")
        XCTAssertTrue(steady.tokens.base.loadRollbackQuarantine().isEmpty)

        // Cold launch failure with HESTIA_BUDGET_HTTP_ENABLED=0 keeps opt-in and token unquarantined.
        let coldToken = Self.storedToken("hdt1.synthetic-cold", tokenID: "slot-cold")
        let cold = try await makeHarness(presenceOnlySupport: nil, token: coldToken, enabled: true)
        XCTAssertTrue(cold.app.presence.isEnabled)
        XCTAssertEqual(cold.tokens.base.load()?.credential.token, "hdt1.synthetic-cold")
        XCTAssertTrue(cold.tokens.base.loadRollbackQuarantine().isEmpty)
        let revokes = await cold.pairingAPI.revokedTokens
        XCTAssertTrue(revokes.isEmpty)

        // Recovery on next refresh enables reporting again.
        await cold.api.setPresenceOnlySupport(.init(supported: true, renewalRetry: true))
        await cold.app.refresh()
        XCTAssertTrue(cold.app.showsPresenceSettings)
        await cold.reporterAPI.resetSignal()
        cold.app.presence.handle(.exited)
        await cold.reporterAPI.waitForReport()
        let reports = await cold.reporterAPI.calls
        XCTAssertEqual(reports.map(\.state), [.away])
    }

    func testNonPresenceAccountsDoNotProbe0133AndKeepRequestsUnchanged() async throws {
        let delegatedFeatures = ServerFeatures(
            authContract: 2, features: [.capabilities, .deviceExchange, .budgetNativeRead],
            qrOrigin: nil, isLegacy: false, budgetDelegatedRead: true
        )
        let nonPresenceCases: [(String, Capabilities, Bool, ServerFeatures)] = [
            ("receipts", Self.receiptsOnlyCapabilities, true, Self.baseWithExchangeFeatures),
            ("own-budget-flag-off", Self.ownBudgetCapabilities, false, Self.baseWithExchangeFeatures),
            ("delegated-budget-no-087", Self.delegatedBudgetCapabilities, true, Self.baseWithExchangeFeatures),
        ]
        for (name, caps, budgetFlag, feats) in nonPresenceCases {
            let h = try await makeHarness(features: feats, capabilities: caps, enabled: true)
            h.app.nativeBudgetEnabled = budgetFlag
            await h.app.refresh()
            let probeCount = await h.api.presenceOnlyProbeCount
            XCTAssertEqual(probeCount, 0, "\(name) must never probe 0.133.0")
        }

        // Receipts, own-budget, and delegated-budget exchanges keep contractVersion == nil on fresh/live.
        let exchangeCases: [(String, Capabilities, ServerFeatures, ExchangedDeviceToken)] = [
            ("receipts", Self.receiptsOnlyCapabilities, Self.baseWithExchangeFeatures,
             Self.exchangedToken("hdt1.synthetic-receipt", tokenID: "slot-r", owner: "budget-owner",
                                 ownerKey: poForeignOwnerKey, scope: .receipts,
                                 permissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue])),
            ("own-budget", Self.ownBudgetCapabilities, Self.baseWithExchangeFeatures,
             Self.exchangedToken("hdt1.synthetic-own", tokenID: "slot-o", owner: "member",
                                 ownerKey: poOwnerKey, scope: .device,
                                 permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue])),
            ("delegated-budget", Self.delegatedBudgetCapabilities, delegatedFeatures,
             Self.exchangedToken("hdt1.synthetic-del", tokenID: "slot-d", owner: "budget-owner",
                                 ownerKey: poForeignOwnerKey, scope: .device,
                                 permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue])),
        ]
        for (name, caps, feats, reply) in exchangeCases {
            let h = try await makeHarness(features: feats, capabilities: caps, enabled: true)
            await h.pairingAPI.enqueue([.success(reply)])
            _ = try await h.app.pairReceiptsByExchange()
            let calls = await h.pairingAPI.exchangeCalls
            XCTAssertEqual(calls.first?.contractVersion, nil, "\(name) must keep default contract header")
            let probeCount = await h.api.presenceOnlyProbeCount
            XCTAssertEqual(probeCount, 0, "\(name) must never probe 0.133.0")
        }

        // Receipt account retired renewal still probes 0.126.0 and sends 0.126.0.
        let retiredReceipt = Self.storedToken(
            "hdt1.synthetic-r-old", tokenID: "slot-ro", owner: "budget-owner", ownerKey: poForeignOwnerKey,
            scope: .receipts, permissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue],
            retired: true
        )
        let renewalHarness = try await makeHarness(
            features: Self.baseWithExchangeFeatures,
            capabilities: Self.receiptsOnlyCapabilities,
            token: retiredReceipt,
            enabled: true,
            connect: false
        )
        await renewalHarness.api.setRenewalRetrySupport(true)
        await renewalHarness.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-r-new", tokenID: "slot-rn", owner: "budget-owner",
                                         ownerKey: poForeignOwnerKey, scope: .receipts,
                                         permissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue])),
        ])
        await renewalHarness.app.connect()
        let renewalCalls = await renewalHarness.pairingAPI.exchangeCalls
        XCTAssertEqual(renewalCalls.first?.contractVersion, DeviceRenewalContract.version)
        let renewal0126 = await renewalHarness.api.renewalRetryProbeCount
        let renewal0133 = await renewalHarness.api.presenceOnlyProbeCount
        XCTAssertGreaterThanOrEqual(renewal0126, 1)
        XCTAssertEqual(renewal0133, 0)
    }

    func testSignOutAndAccountSwitchDuring0133ProbeAndExchange() async throws {
        // Sign-out during 0.133.0 probe publishes nothing.
        let probeSignOut = try await makeHarness(connect: false)
        await probeSignOut.api.armPresenceOnlyProbeGate()
        let connectTask = Task { await probeSignOut.app.connect() }
        await probeSignOut.api.waitForPresenceOnlyProbe()
        _ = await probeSignOut.app.signOut()
        await probeSignOut.api.releasePresenceOnlyProbe()
        await connectTask.value
        XCTAssertEqual(probeSignOut.app.phase, .needsAuth)
        XCTAssertFalse(probeSignOut.app.showsPresenceSettings)
        XCTAssertNil(probeSignOut.tokens.base.load())

        // Account switch during 0.133.0 probe publishes nothing for the old account.
        let probeSwitch = try await makeHarness(
            actor: "alice",
            capabilities: Capabilities(user: "alice", installation: [.presenceReport]),
            connect: false
        )
        await probeSwitch.api.armPresenceOnlyProbeGate()
        let switchConnectTask = Task { await probeSwitch.app.connect() }
        await probeSwitch.api.waitForPresenceOnlyProbe()
        await probeSwitch.api.setCapabilities(Capabilities(user: "bob", installation: []))
        await probeSwitch.app.login(user: "bob", password: "pw")
        await probeSwitch.api.releasePresenceOnlyProbe()
        await switchConnectTask.value
        XCTAssertEqual(probeSwitch.session.currentSnapshot()?.actor, "bob")
        XCTAssertFalse(probeSwitch.app.showsPresenceSettings)
        XCTAssertNil(probeSwitch.tokens.base.load())

        // Sign-out during presence-only exchange revokes the late token and leaves nothing installed.
        let exSignOut = try await makeHarness(enabled: true)
        await exSignOut.pairingAPI.armExchangeGate()
        await exSignOut.pairingAPI.resetRevokeFinished()
        let manualPair = Task { try? await exSignOut.app.pairReceiptsByExchange() }
        await exSignOut.pairingAPI.waitForExchange()
        _ = await exSignOut.app.signOut()
        await exSignOut.pairingAPI.releaseExchange()
        await manualPair.value
        await exSignOut.pairingAPI.waitForRevokeFinished()
        XCTAssertNil(exSignOut.tokens.base.load())
        let revoked = await exSignOut.pairingAPI.revokedTokens
        XCTAssertEqual(revoked.count, 1)

        // Account switch during presence-only exchange revokes the old account's late token.
        let exSwitch = try await makeHarness(
            actor: "alice",
            capabilities: Capabilities(user: "alice", installation: [.presenceReport]),
            enabled: true
        )
        await exSwitch.pairingAPI.armExchangeGate()
        await exSwitch.pairingAPI.resetRevokeFinished()
        let alicePair = Task { try? await exSwitch.app.pairReceiptsByExchange() }
        await exSwitch.pairingAPI.waitForExchange()
        await exSwitch.api.setCapabilities(Capabilities(user: "bob", installation: []))
        await exSwitch.app.login(user: "bob", password: "pw")
        await exSwitch.pairingAPI.releaseExchange()
        await alicePair.value
        await exSwitch.pairingAPI.waitForRevokeFinished()
        XCTAssertEqual(exSwitch.session.currentSnapshot()?.actor, "bob")
        XCTAssertNil(exSwitch.tokens.base.load())
        let bobRevoked = await exSwitch.pairingAPI.revokedTokens
        XCTAssertEqual(bobRevoked.count, 1)
    }

    func testRefusesForeignOwnerExtraPermissionsWrongScopeDuplicatesAndLostGrant() async throws {
        let invalidResponses: [(String, ExchangedDeviceToken)] = [
            ("foreign-owner", Self.exchangedToken("hdt1.bad-1", owner: "other", ownerKey: poForeignOwnerKey)),
            ("extra-perm", Self.exchangedToken("hdt1.bad-2", permissions: [Permission.presenceReport.rawValue, Permission.budgetView.rawValue])),
            ("wrong-scope", Self.exchangedToken("hdt1.bad-3", scope: .device)),
            ("duplicate-perm", Self.exchangedToken("hdt1.bad-4", permissions: [Permission.presenceReport.rawValue, Permission.presenceReport.rawValue])),
            ("empty-perm", Self.exchangedToken("hdt1.bad-5", permissions: [])),
        ]
        for (name, response) in invalidResponses {
            let h = try await makeHarness(enabled: true)
            await h.pairingAPI.enqueue([.success(response)])
            do {
                _ = try await h.app.pairReceiptsByExchange()
                XCTFail("Expected \(name) to be rejected")
            } catch {}
            XCTAssertNil(h.tokens.base.load(), "\(name) must never be installed")
        }

        // Lost presence.report grant ends opt-in and stops reporting as today.
        let active = Self.storedToken("hdt1.synthetic-lost", tokenID: "slot-lost")
        let lost = try await makeHarness(token: active, enabled: true)
        await lost.api.setCapabilities(Capabilities(user: "member", installation: []))
        await lost.app.refresh()
        XCTAssertFalse(lost.app.showsPresenceSettings)
        XCTAssertFalse(lost.app.presence.isEnabled)
        lost.app.presence.handle(.exited)
        let calls = await lost.reporterAPI.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testPermissionChangesDoNotLoopAndManagerRemovalDoesNotReenroll() async throws {
        // Gains own budget later: no rotation loop, offers Unpair rather than rotating Pair again.
        let poToken = Self.storedToken("hdt1.synthetic-upgrade", tokenID: "slot-up")
        let upgraded = try await makeHarness(
            features: Self.baseWithExchangeFeatures,
            capabilities: Self.ownBudgetCapabilities,
            token: poToken,
            enabled: true
        )
        XCTAssertFalse(upgraded.app.offersRotatingDevicePair)
        await upgraded.app.refresh()
        let upgradeCalls = await upgraded.pairingAPI.exchangeCalls
        XCTAssertTrue(upgradeCalls.isEmpty, "Presence-only token must not loop rotating for own budget")

        // Gains delegated budget later: notice guides unpair+pair, no rotation loop.
        let delegatedFeatures = ServerFeatures(
            authContract: 2, features: [.capabilities, .deviceExchange, .budgetNativeRead],
            qrOrigin: nil, isLegacy: false, budgetDelegatedRead: true
        )
        let delegated = try await makeHarness(
            features: delegatedFeatures,
            capabilities: Self.delegatedBudgetCapabilities,
            token: poToken,
            enabled: true
        )
        XCTAssertNotNil(delegated.app.budgetPairingNotice)
        let delegatedCalls = await delegated.pairingAPI.exchangeCalls
        XCTAssertTrue(delegatedCalls.isEmpty)

        // Manager removal: phone must not re-enroll by itself on refresh or foreground.
        let removed = try await makeHarness(enabled: true)
        removed.app.presence.markRemoved()
        let callsBefore = await removed.pairingAPI.exchangeCalls.count
        await removed.app.refresh()
        removed.app.enterForeground()
        let callsAfter = await removed.pairingAPI.exchangeCalls.count
        XCTAssertEqual(callsAfter, callsBefore)
    }

    func testWithdrawOnceSkipsRotationForJournaledPresenceOnlyPrior() async throws {
        let prior = Self.storedToken("hdt1.synthetic-journal", tokenID: "slot-j")
        let h = try await makeHarness(token: prior, enabled: true)
        let record = RotationJournalRecord(
            state: .outcomeUnknown, server: poOrigin, capturedActor: "member",
            expectedOwnerKey: poOwnerKey, slotTokenID: "slot-j", priorToken: prior
        )
        try h.tokens.saveRotationJournal([record])
        h.tokens.resetSignals()
        await h.pairingAPI.resetRevokeFinished()
        h.app.setPresenceEnabled(false)
        await h.tokens.clearedSignal.wait()
        await h.pairingAPI.waitForRevokeFinished()

        let exchanges = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(exchanges.isEmpty, "Journaled presence-only withdrawal must revoke directly without 403 rotation")
        let revoked = await h.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, ["hdt1.synthetic-journal"])
    }

    func testPresenceOnlyRetiredPriorInvalidClearsWithoutPresenceOptInFalse() async throws {
        let ended = Self.storedToken("hdt1.synthetic-ended-inv", tokenID: "slot-inv", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([.failure(.http(status: 409, code: "device_token_prior_invalid"))])
        await h.app.connect()

        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls, [.init(actor: "member", priorToken: "hdt1.synthetic-ended-inv",
                                     presenceOptIn: true, contractVersion: PresenceOnlyExchangeContract.version)])
        XCTAssertNil(h.tokens.base.load())
        XCTAssertTrue(h.app.presence.isRemoved)
    }

    func testAccountDowngradedToPresenceOnlyRevokesOldBudgetPresenceTokenOnOptOut() async throws {
        let oldBudgetToken = Self.storedToken(
            "hdt1.synthetic-old-budget", tokenID: "slot-old-b",
            owner: "budget-owner", ownerKey: poForeignOwnerKey, scope: .receipts,
            permissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue]
        )
        let h = try await makeHarness(token: oldBudgetToken, enabled: true)
        h.tokens.resetSignals()
        await h.pairingAPI.resetRevokeFinished()
        h.app.setPresenceEnabled(false)
        await h.tokens.clearedSignal.wait()
        await h.pairingAPI.waitForRevokeFinished()

        XCTAssertNil(h.tokens.base.load())
        let revoked = await h.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, ["hdt1.synthetic-old-budget"])
        let exchanges = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(exchanges.isEmpty)
    }
}
