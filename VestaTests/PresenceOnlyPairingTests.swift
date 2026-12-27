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
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(returning: true) }
    }

    private func timeoutWaiter() {
        guard !signaled else { return }
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(returning: false) }
    }

    func wait(timeout: Duration = .seconds(5), file: StaticString = #filePath, line: UInt = #line) async {
        if signaled { return }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            await timeoutWaiter()
        }
        let ok = await withCheckedContinuation { waiters.append($0) }
        timer.cancel()
        if !ok {
            XCTFail("Timed out waiting for signal", file: file, line: line)
        }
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
    private var holdCapabilities = false
    private var capabilitiesEntered = AsyncSignal()
    private var capabilitiesGate: CheckedContinuation<Void, Never>?

    init(features: ServerFeatures, capabilities: Capabilities,
         presenceOnlySupport: PresenceOnlyExchangeSupport? = .init(supported: true, renewalRetry: true)) {
        featuresResult = .success(features)
        capabilitiesResult = .success(capabilities)
        presenceOnlyProbeResult = presenceOnlySupport
    }

    func setFeatures(_ features: ServerFeatures) { featuresResult = .success(features) }
    func setCapabilities(_ capabilities: Capabilities) { capabilitiesResult = .success(capabilities) }
    func setCapabilitiesError(_ error: any Error) { capabilitiesResult = .failure(error) }
    func setPresenceOnlySupport(_ support: PresenceOnlyExchangeSupport?) { presenceOnlyProbeResult = support }
    func setRenewalRetrySupport(_ supported: Bool) { renewalRetryProbeResult = supported }

    func armCapabilitiesGate() {
        holdCapabilities = true
        capabilitiesEntered = AsyncSignal()
    }

    func waitForCapabilities() async {
        await capabilitiesEntered.wait()
    }

    func releaseCapabilities() {
        holdCapabilities = false
        capabilitiesGate?.resume()
        capabilitiesGate = nil
    }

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
        if holdCapabilities {
            await capabilitiesEntered.signal()
            await withCheckedContinuation { capabilitiesGate = $0 }
        }
        return try capabilitiesResult.get()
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
    func remoteLogout(token: String, origin: URL) async -> LogoutOutcome { .revoked }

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
    var stateAnswer: ReportedPresence?
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?

    func setAuthorization(_ auth: PresenceLocationAuthorization) {
        authorization = auth
        onEvent?(.authorizationChanged(auth))
    }

    func requestWhenInUse() {}
    func requestAlways() {}
    func currentLocation() async throws -> HomeLocation { poHome }
    func startMonitoring(home: HomeLocation, radius: Double) { monitoredHome = home }
    func stopMonitoring() { monitoredHome = nil }
    func requestState() {
        if let stateAnswer { onEvent?(.determined(stateAnswer)) }
    }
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

    nonisolated static func exchangedToken(
        _ token: String,
        tokenID: String = "slot-1",
        actor: String = "member",
        owner: String? = nil,
        ownerKey: String = poOwnerKey,
        scope: DeviceTokenScope = .receipts,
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
        scope: DeviceTokenScope = .receipts,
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
        XCTAssertFalse(h.app.showsDevicePairingSettings, "Hidden until Always + Home consent is ready (no dead button)")
        let beforeHome = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(beforeHome.isEmpty, "Must not pair until Home is set and Always is granted")

        h.location.setAuthorization(.whenInUse)
        await h.app.setPresenceHome()
        XCTAssertFalse(h.app.showsDevicePairingSettings, "Still hidden while Always is missing")
        let beforeAlways = await h.pairingAPI.exchangeCalls
        XCTAssertTrue(beforeAlways.isEmpty)

        h.location.setAuthorization(.always)
        await h.app.setPresenceHome()
        await h.tokens.savedSignal.wait()
        XCTAssertTrue(h.app.showsDevicePairingSettings)
        XCTAssertTrue(h.app.hasBoundDeviceForSettings)
        XCTAssertEqual(h.app.pairingSectionTitle.key, "Away alarm")

        // A phone that already has a token keeps its pairing section (Unpair) even without Always.
        h.location.setAuthorization(.whenInUse)
        XCTAssertTrue(h.app.showsDevicePairingSettings)
        h.location.setAuthorization(.always)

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

    private func waitUntilNotBusy(_ pairing: ReceiptPairing, timeout: Duration = .seconds(5),
                                  file: StaticString = #filePath, line: UInt = #line) async {
        while pairing.isBusy {
            let signal = AsyncSignal()
            withObservationTracking {
                _ = pairing.isBusy
            } onChange: {
                Task { await signal.signal() }
            }
            if !pairing.isBusy { return }
            await signal.wait(timeout: timeout, file: file, line: line)
        }
    }

    func testPresenceOnlyOptOutOfflineQueuesRevocationAndRetriesOnForeground() async throws {
        let live = Self.storedToken("hdt1.synthetic-offline", tokenID: "slot-off")
        let h = try await makeHarness(token: live, enabled: true)
        await h.pairingAPI.setRevokeError(URLError(.notConnectedToInternet))

        h.tokens.resetSignals()
        await h.pairingAPI.resetRevokeFinished()
        h.app.setPresenceEnabled(false)
        await h.tokens.pendingAddedSignal.wait()
        await waitUntilNotBusy(h.app.receiptPairing)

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
        // On a server confirming 0.133.0 + renewal retry, opt-out sends prior_token with presence_opt_in: false once
        // so hestia drops any unused renewal successor created before a lost answer; 403 budget_forbidden clears it.
        let ended = Self.storedToken("hdt1.synthetic-ended", tokenID: "slot-ended", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")),
            .failure(.http(status: 403, code: "budget_forbidden")),
        ])
        await h.app.connect()
        XCTAssertEqual(h.app.receiptPairing.status, .pairAgain)

        h.tokens.resetSignals()
        h.app.setPresenceEnabled(false)
        await h.tokens.clearedSignal.wait()
        XCTAssertFalse(h.app.presence.isEnabled)
        XCTAssertNil(h.tokens.base.load())
        XCTAssertFalse(h.app.receiptPairing.hasPendingRetiredRenewal(for: h.session.currentSnapshot()))
        XCTAssertEqual(h.app.receiptPairing.status, .notPaired)
        let callsAfterOptOut = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(callsAfterOptOut, [
            .init(actor: "member", priorToken: "hdt1.synthetic-ended", presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
        ])

        await h.app.refresh()
        let countAfterRefresh = await h.pairingAPI.exchangeCalls.count
        XCTAssertEqual(countAfterRefresh, 2, "Ended token cleared after 403 must never renew or loop")

        // Offline opt-out keeps the ended token marked optOutPending, never renews with opt-in on, and retries on foreground.
        let offlineEnded = Self.storedToken("hdt1.synthetic-ended-off", tokenID: "slot-ended-off", retired: true)
        let offline = try await makeHarness(token: offlineEnded, enabled: true, connect: false)
        await offline.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")),
            .failure(.http(status: 503, code: "auth_unavailable")),
            .failure(.http(status: 403, code: "budget_forbidden")),
        ])
        await offline.app.connect()
        await offline.pairingAPI.resetExchangeFinished()
        offline.app.setPresenceEnabled(false)
        await offline.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(offline.app.receiptPairing)
        XCTAssertFalse(offline.app.presence.isEnabled)
        XCTAssertEqual(offline.tokens.base.load()?.optOutPending, true)
        XCTAssertEqual(offline.app.receiptPairing.status, .notPaired)
        XCTAssertFalse(offline.app.receiptPairing.hasPendingRetiredRenewal(for: offline.session.currentSnapshot()))

        offline.tokens.resetSignals()
        offline.app.enterForeground()
        await offline.tokens.clearedSignal.wait()
        XCTAssertNil(offline.tokens.base.load())
        let offlineCalls = await offline.pairingAPI.exchangeCalls
        XCTAssertEqual(offlineCalls, [
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-off", presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-off", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-off", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
        ])

        // Without renewalRetry confirmed on 0.133.0, clear locally without sending 0.133.0 opt-out.
        let noRetryEnded = Self.storedToken("hdt1.synthetic-ended-nr", tokenID: "slot-ended-nr", retired: true)
        let noRetry = try await makeHarness(
            presenceOnlySupport: .init(supported: true, renewalRetry: false),
            token: noRetryEnded, enabled: true, connect: false
        )
        await noRetry.pairingAPI.enqueue([.failure(.http(status: 503, code: "auth_unavailable"))])
        await noRetry.app.connect()
        let beforeNoRetry = await noRetry.pairingAPI.exchangeCalls.count
        noRetry.app.setPresenceEnabled(false)
        XCTAssertNil(noRetry.tokens.base.load())
        let afterNoRetry = await noRetry.pairingAPI.exchangeCalls.count
        XCTAssertEqual(afterNoRetry, beforeNoRetry)
    }

    func testPresenceOnlyQuickOffThenOnDuringEndedOptOutStartsPendingPair() async throws {
        let ended = Self.storedToken("hdt1.synthetic-ended-race", tokenID: "slot-ended-race", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")),
            .failure(.http(status: 403, code: "budget_forbidden")),
            .success(Self.exchangedToken("hdt1.synthetic-repaired", tokenID: "slot-repaired")),
        ])
        await h.app.connect()

        // Hold the single 0.133.0 opt-out drop request, turn reporting back ON and set home while it is in flight, then release.
        await h.pairingAPI.armExchangeGate()
        h.app.setPresenceEnabled(false)
        await h.pairingAPI.waitForExchange()
        h.app.setPresenceEnabled(true)
        await h.app.setPresenceHome()
        h.tokens.resetSignals()
        await h.pairingAPI.releaseExchange()

        await h.tokens.savedSignal.wait()
        XCTAssertTrue(h.app.presence.isEnabled)
        XCTAssertEqual(h.tokens.base.load()?.credential.token, "hdt1.synthetic-repaired")
        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls, [
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-race", presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-race", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: nil, presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
        ])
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
            XCTAssertEqual(calls.count, 2, "\(name) must send automatic + manual exchange")
            for call in calls {
                XCTAssertNil(call.contractVersion, "\(name) must keep default contract header")
            }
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
        XCTAssertEqual(renewalCalls.count, 1)
        XCTAssertEqual(try XCTUnwrap(renewalCalls.first).contractVersion, DeviceRenewalContract.version)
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
        // Gains own budget later: not paired for receipts/budget (no scan button), presence keeps working,
        // no rotation loop, offers Unpair rather than rotating Pair again.
        let poToken = Self.storedToken("hdt1.synthetic-upgrade", tokenID: "slot-up")
        let upgraded = try await makeHarness(
            features: Self.baseWithExchangeFeatures,
            capabilities: Self.ownBudgetCapabilities,
            token: poToken,
            enabled: true
        )
        XCTAssertEqual(upgraded.app.receiptPairing.status, .notPaired)
        XCTAssertFalse(upgraded.app.canCaptureReceipt)
        XCTAssertNotNil(upgraded.app.receiptPairing.presenceCredential(for: upgraded.session.currentSnapshot()))
        XCTAssertFalse(upgraded.app.offersRotatingDevicePair)
        await upgraded.app.refresh()
        let upgradeCalls = await upgraded.pairingAPI.exchangeCalls
        XCTAssertTrue(upgradeCalls.isEmpty, "Presence-only token must not loop rotating for own budget")

        // Manual upgrade while Always is temporarily missing refuses instead of silently dropping presence.report.
        upgraded.location.setAuthorization(.whenInUse)
        let refusedUpgrade = try await upgraded.app.pairReceiptsByExchange()
        XCTAssertFalse(refusedUpgrade)
        XCTAssertEqual(upgraded.tokens.base.load()?.credential.token, "hdt1.synthetic-upgrade")

        // Once Always is granted, manual pair issues fresh on default contract and revokes the presence-only token.
        upgraded.location.setAuthorization(.always)
        await upgraded.pairingAPI.enqueue([
            .success(Self.exchangedToken(
                "hdt1.synthetic-upgraded", tokenID: "slot-up-new", owner: "member", ownerKey: poOwnerKey,
                scope: .device, permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue]
            )),
        ])
        upgraded.tokens.resetSignals()
        await upgraded.pairingAPI.resetRevokeFinished()
        let didUpgrade = try await upgraded.app.pairReceiptsByExchange()
        XCTAssertTrue(didUpgrade)
        await upgraded.pairingAPI.waitForRevokeFinished()
        let manualCalls = await upgraded.pairingAPI.exchangeCalls
        XCTAssertEqual(manualCalls, [.init(actor: "member", priorToken: nil, presenceOptIn: true, contractVersion: nil)])
        let revokedAfterUpgrade = await upgraded.pairingAPI.revokedTokens
        XCTAssertEqual(revokedAfterUpgrade, ["hdt1.synthetic-upgrade"])
        XCTAssertEqual(upgraded.tokens.base.load()?.deviceScope, .device)

        // Gains receipts later: canCaptureReceipt stays false (no scan button), no loop.
        let receiptsUpgrade = try await makeHarness(
            features: Self.baseWithExchangeFeatures,
            capabilities: Self.receiptsOnlyCapabilities,
            token: poToken,
            enabled: true
        )
        XCTAssertEqual(receiptsUpgrade.app.receiptPairing.status, .notPaired)
        XCTAssertFalse(receiptsUpgrade.app.canCaptureReceipt)
        XCTAssertNotNil(receiptsUpgrade.app.receiptPairing.presenceCredential(for: receiptsUpgrade.session.currentSnapshot()))
        XCTAssertFalse(receiptsUpgrade.app.offersRotatingDevicePair)
        await receiptsUpgrade.app.refresh()
        let receiptsAutoCalls = await receiptsUpgrade.pairingAPI.exchangeCalls
        XCTAssertTrue(receiptsAutoCalls.isEmpty)

        // Gains delegated budget later: notice guides unpair+pair, no rotation loop; manual pair issues fresh.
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
        XCTAssertEqual(delegated.app.receiptPairing.status, .notPaired)
        let delegatedCalls = await delegated.pairingAPI.exchangeCalls
        XCTAssertTrue(delegatedCalls.isEmpty)
        await delegated.pairingAPI.enqueue([
            .success(Self.exchangedToken(
                "hdt1.synthetic-del-new", tokenID: "slot-del-new", owner: "budget-owner",
                ownerKey: poForeignOwnerKey, scope: .device,
                permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue]
            )),
        ])
        let didDelegateUpgrade = try await delegated.app.pairReceiptsByExchange()
        XCTAssertTrue(didDelegateUpgrade)
        let delCalls = await delegated.pairingAPI.exchangeCalls
        XCTAssertEqual(delCalls, [.init(actor: "member", priorToken: nil, presenceOptIn: true, contractVersion: nil)])

        // Manager removal: phone must not re-enroll by itself on refresh or foreground.
        let removed = try await makeHarness(enabled: true)
        removed.app.presence.markRemoved()
        let callsBefore = await removed.pairingAPI.exchangeCalls.count
        await removed.app.refresh()
        removed.app.enterForeground()
        let callsAfter = await removed.pairingAPI.exchangeCalls.count
        XCTAssertEqual(callsAfter, callsBefore)
    }

    func testPresenceOnlyRotationAndRenewalWorkWithoutLocationConsentButFreshRequiresConsent() async throws {
        // Fresh pair without Always consent must not exchange.
        let fresh = try await makeHarness(enabled: true)
        fresh.location.setAuthorization(.whenInUse)
        let didFresh = try await fresh.app.pairReceiptsByExchange()
        XCTAssertFalse(didFresh)
        let freshCalls = await fresh.pairingAPI.exchangeCalls
        XCTAssertTrue(freshCalls.isEmpty)

        // Live rotation with an enrolled presence-only token proceeds even without Always consent.
        let live = Self.storedToken("hdt1.synthetic-noconsent-live", tokenID: "slot-nc")
        let rot = try await makeHarness(token: live, enabled: true)
        rot.location.setAuthorization(.whenInUse)
        await rot.pairingAPI.enqueue([.success(Self.exchangedToken("hdt1.synthetic-noconsent-rot", tokenID: "slot-nc"))])
        let didRotate = try await rot.app.pairReceiptsByExchange()
        XCTAssertTrue(didRotate)
        XCTAssertEqual(rot.tokens.base.load()?.credential.token, "hdt1.synthetic-noconsent-rot")

        // Fallback after 409 prior_invalid is fresh issuance, so it must NOT run without Always consent.
        let invalidPrior = Self.storedToken("hdt1.synthetic-nc-inv", tokenID: "slot-nc-inv")
        let fallback = try await makeHarness(token: invalidPrior, enabled: true)
        fallback.location.setAuthorization(.whenInUse)
        await fallback.pairingAPI.enqueue([.failure(.http(status: 409, code: "device_token_prior_invalid"))])
        let didFallback = try await fallback.app.pairReceiptsByExchange()
        XCTAssertFalse(didFallback)
        let fallbackCalls = await fallback.pairingAPI.exchangeCalls
        XCTAssertEqual(fallbackCalls.count, 1)
        XCTAssertNil(fallback.tokens.base.load())

        // Ended-token renewal proceeds even without Always consent.
        let retired = Self.storedToken("hdt1.synthetic-nc-old", tokenID: "slot-nc-old", retired: true)
        let renew = try await makeHarness(token: retired, enabled: true, connect: false)
        renew.location.setAuthorization(.whenInUse)
        await renew.pairingAPI.enqueue([.success(Self.exchangedToken("hdt1.synthetic-nc-new", tokenID: "slot-nc-new"))])
        await renew.app.connect()
        XCTAssertEqual(renew.tokens.base.load()?.credential.token, "hdt1.synthetic-nc-new")

        // Journal recovery proceeds even without Always consent.
        let prior = Self.storedToken("hdt1.synthetic-nc-j", tokenID: "slot-nc-j")
        let journalH = try await makeHarness(token: prior, enabled: true, connect: false)
        journalH.location.setAuthorization(.whenInUse)
        try journalH.tokens.saveRotationJournal([
            RotationJournalRecord(state: .outcomeUnknown, server: poOrigin, capturedActor: "member",
                                  expectedOwnerKey: poOwnerKey, slotTokenID: "slot-nc-j", priorToken: prior),
        ])
        await journalH.pairingAPI.enqueue([.success(Self.exchangedToken("hdt1.synthetic-nc-j-new", tokenID: "slot-nc-j"))])
        await journalH.app.connect()
        XCTAssertEqual(journalH.tokens.base.load()?.credential.token, "hdt1.synthetic-nc-j-new")
    }

    func testFormerDelegateRebindsToActorOnRotationRenewalAndJournalRecovery() async throws {
        let formerToken = Self.storedToken(
            "hdt1.synthetic-former-live", tokenID: "slot-rebind",
            actor: "member", owner: "former-owner", ownerKey: poForeignOwnerKey,
            scope: .device, permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue]
        )

        // Live rotation re-binds owner and owner_key to actor while keeping token_id.
        let live = try await makeHarness(token: formerToken, enabled: true)
        await live.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-rebound-live", tokenID: "slot-rebind",
                                         actor: "member", owner: "member", ownerKey: poOwnerKey,
                                         scope: .receipts, permissions: [Permission.presenceReport.rawValue])),
        ])
        let rotated = try await live.app.pairReceiptsByExchange()
        XCTAssertTrue(rotated)
        XCTAssertEqual(live.tokens.base.load()?.owner, "member")
        XCTAssertEqual(live.tokens.base.load()?.ownerKey, poOwnerKey)
        XCTAssertEqual(live.tokens.base.load()?.credential.tokenID, "slot-rebind")
        XCTAssertEqual(live.tokens.base.load()?.issuedPermissions, [Permission.presenceReport.rawValue])

        // Ended-token renewal re-binds owner and owner_key to actor with a new token_id.
        let formerRetired = Self.storedToken(
            "hdt1.synthetic-former-old", tokenID: "slot-old-del",
            actor: "member", owner: "former-owner", ownerKey: poForeignOwnerKey,
            scope: .device, permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue],
            retired: true
        )
        let renew = try await makeHarness(token: formerRetired, enabled: true, connect: false)
        await renew.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-rebound-new", tokenID: "slot-new-self",
                                         actor: "member", owner: "member", ownerKey: poOwnerKey,
                                         scope: .receipts, permissions: [Permission.presenceReport.rawValue])),
        ])
        await renew.app.connect()
        XCTAssertEqual(renew.tokens.base.load()?.owner, "member")
        XCTAssertEqual(renew.tokens.base.load()?.ownerKey, poOwnerKey)
        XCTAssertEqual(renew.tokens.base.load()?.credential.tokenID, "slot-new-self")

        // Journal recovery after lost answer accepts the re-bound replacement and clears old foreign-owner records.
        let journalH = try await makeHarness(token: formerToken, enabled: true, connect: false)
        try journalH.tokens.saveRotationJournal([
            RotationJournalRecord(state: .outcomeUnknown, server: poOrigin, capturedActor: "member",
                                  expectedOwnerKey: poForeignOwnerKey, slotTokenID: "slot-rebind", priorToken: formerToken),
        ])
        await journalH.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-rebound-j", tokenID: "slot-rebind",
                                         actor: "member", owner: "member", ownerKey: poOwnerKey,
                                         scope: .receipts, permissions: [Permission.presenceReport.rawValue])),
        ])
        await journalH.app.connect()
        XCTAssertEqual(journalH.tokens.base.load()?.credential.token, "hdt1.synthetic-rebound-j")
        XCTAssertEqual(journalH.tokens.base.load()?.owner, "member")
        XCTAssertTrue(journalH.tokens.base.loadRotationJournal().isEmpty)

        // Relaunch promoting a persisted `.replaced` journal record succeeds even before capabilities load.
        let reboundReplacement = Self.storedToken(
            "hdt1.synthetic-rebound-replaced", tokenID: "slot-rebind",
            actor: "member", owner: "member", ownerKey: poOwnerKey,
            scope: .receipts, permissions: [Permission.presenceReport.rawValue]
        )
        let promoStore = ObservingTokenStore(formerToken)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence-only.promo.\(UUID())"))
        let promoSession = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                                  keychain: TestSessionKeychain())
        try promoSession.commitAuthoritative(origin: poOrigin, actor: "member", token: "v2.synthetic.promo")
        try promoStore.saveRotationJournal([
            RotationJournalRecord(state: .replaced, server: poOrigin, capturedActor: "member",
                                  expectedOwnerKey: poForeignOwnerKey, slotTokenID: "slot-rebind",
                                  priorToken: formerToken, replacement: reboundReplacement),
        ])
        let promoPairing = ReceiptPairing(api: POPairingAPI(), store: promoStore, serverURL: { poOrigin })
        promoPairing.bindSessionStore(promoSession)
        promoPairing.setServerFeatures(
            ServerFeatures(authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil, isLegacy: false,
                           supportsPresenceOnlyDeviceExchange: true, presenceOnlyRenewalRetry: true),
            capabilities: nil
        )
        promoPairing.refreshStatus()
        XCTAssertEqual(promoStore.base.load()?.credential.token, "hdt1.synthetic-rebound-replaced")
        XCTAssertTrue(promoStore.base.loadRotationJournal().isEmpty)

        // An already self-bound token whose owner_key unexpectedly changes is still refused.
        let selfToken = Self.storedToken("hdt1.synthetic-self-live", tokenID: "slot-self")
        let badChange = try await makeHarness(token: selfToken, enabled: true)
        await badChange.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-bad-key", tokenID: "slot-self",
                                         actor: "member", owner: "member", ownerKey: poForeignOwnerKey,
                                         scope: .receipts, permissions: [Permission.presenceReport.rawValue])),
        ])
        do {
            _ = try await badChange.app.pairReceiptsByExchange()
            XCTFail("Expected self-bound owner_key change to be rejected")
        } catch {}
        XCTAssertEqual(badChange.tokens.base.load()?.credential.token, "hdt1.synthetic-self-live")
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

        // Former delegate with an unresolved rotation journal (foreign owner, budget.view + presence.report)
        // must also revoke directly without hitting the silent exchange return-false backoff loop.
        let formerPrior = Self.storedToken(
            "hdt1.synthetic-former-journal", tokenID: "slot-fj",
            actor: "member", owner: "former-owner", ownerKey: poForeignOwnerKey,
            scope: .device, permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue]
        )
        let formerH = try await makeHarness(token: formerPrior, enabled: true)
        try formerH.tokens.saveRotationJournal([
            RotationJournalRecord(state: .outcomeUnknown, server: poOrigin, capturedActor: "member",
                                  expectedOwnerKey: poForeignOwnerKey, slotTokenID: "slot-fj", priorToken: formerPrior),
        ])
        formerH.tokens.resetSignals()
        await formerH.pairingAPI.resetRevokeFinished()
        formerH.app.setPresenceEnabled(false)
        await formerH.tokens.clearedSignal.wait()
        await formerH.pairingAPI.waitForRevokeFinished()

        let formerExchanges = await formerH.pairingAPI.exchangeCalls
        XCTAssertTrue(formerExchanges.isEmpty, "Former-delegate journaled withdrawal must revoke directly")
        let formerRevoked = await formerH.pairingAPI.revokedTokens
        XCTAssertEqual(formerRevoked, ["hdt1.synthetic-former-journal"])
        XCTAssertTrue(formerH.tokens.base.loadRotationJournal().isEmpty)
    }

    func testEndedOptOutPendingCompletesDropBeforeFreshPairAfterReenableAndManualPair() async throws {
        // Re-enabling reporting while optOutPending is stored must finish the 0.133.0 drop before pairing fresh.
        let ended = Self.storedToken("hdt1.synthetic-ended-pending", tokenID: "slot-ep", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")), // initial renewal
            .failure(.http(status: 503, code: "auth_unavailable")), // opt-out drop offline
            .failure(.http(status: 503, code: "auth_unavailable")), // retry drop on re-enable fails
            .failure(.http(status: 403, code: "budget_forbidden")), // manual pair retry drop succeeds
            .success(Self.exchangedToken("hdt1.synthetic-ep-fresh", tokenID: "slot-ep-fresh")),
        ])
        await h.app.connect()

        await h.pairingAPI.resetExchangeFinished()
        h.app.setPresenceEnabled(false)
        await h.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(h.app.receiptPairing)
        XCTAssertEqual(h.tokens.base.load()?.optOutPending, true)

        await h.pairingAPI.resetExchangeFinished()
        h.app.setPresenceEnabled(true)
        await h.app.setPresenceHome()
        await h.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(h.app.receiptPairing)
        XCTAssertEqual(h.tokens.base.load()?.optOutPending, true, "Failed drop must keep optOutPending and not pair yet")
        let afterFailedDrop = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(afterFailedDrop.count, 3)
        XCTAssertEqual(afterFailedDrop.last, .init(actor: "member", priorToken: "hdt1.synthetic-ended-pending",
                                                   presenceOptIn: false, contractVersion: PresenceOnlyExchangeContract.version))

        h.tokens.resetSignals()
        let didPair = try await h.app.pairReceiptsByExchange()
        XCTAssertTrue(didPair)
        XCTAssertEqual(h.tokens.base.load()?.credential.token, "hdt1.synthetic-ep-fresh")
        let allCalls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(allCalls, [
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-pending", presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-pending", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-pending", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: "hdt1.synthetic-ended-pending", presenceOptIn: false,
                  contractVersion: PresenceOnlyExchangeContract.version),
            .init(actor: "member", priorToken: nil, presenceOptIn: true,
                  contractVersion: PresenceOnlyExchangeContract.version),
        ])

        // Re-enable path: once the drop succeeds with 403, the pending fresh pair starts automatically.
        let endedAuto = Self.storedToken("hdt1.synthetic-ep-auto", tokenID: "slot-ep-auto", retired: true)
        let autoH = try await makeHarness(token: endedAuto, enabled: true, connect: false)
        await autoH.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")), // initial renewal
            .failure(.http(status: 503, code: "auth_unavailable")), // opt-out drop offline
            .failure(.http(status: 403, code: "budget_forbidden")), // drop on re-enable succeeds
            .success(Self.exchangedToken("hdt1.synthetic-ep-auto-fresh", tokenID: "slot-ep-auto-fresh")),
        ])
        await autoH.app.connect()
        await autoH.pairingAPI.resetExchangeFinished()
        autoH.app.setPresenceEnabled(false)
        await autoH.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(autoH.app.receiptPairing)

        autoH.tokens.resetSignals()
        autoH.app.setPresenceEnabled(true)
        await autoH.app.setPresenceHome()
        await autoH.tokens.savedSignal.wait()
        XCTAssertEqual(autoH.tokens.base.load()?.credential.token, "hdt1.synthetic-ep-auto-fresh")
        let autoCalls = await autoH.pairingAPI.exchangeCalls
        XCTAssertEqual(autoCalls.map(\.presenceOptIn), [true, false, false, true])
        XCTAssertNil(autoCalls.last?.priorToken)
    }

    func testReceiptsAccountRollsBackImmediatelyWhenDeviceExchangeWithdrawn() async throws {
        let receiptToken = Self.storedToken(
            "hdt1.synthetic-receipt-live", tokenID: "slot-rl",
            owner: "budget-owner", ownerKey: poForeignOwnerKey, scope: .receipts,
            permissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue]
        )
        let h = try await makeHarness(
            features: Self.baseWithExchangeFeatures,
            capabilities: Self.receiptsOnlyCapabilities,
            token: receiptToken,
            enabled: true
        )
        XCTAssertNotNil(h.tokens.base.load())

        // Withdraw device_exchange from the base probe and hold capabilities.
        await h.api.setFeatures(Self.baseNoBudgetFeatures)
        await h.api.armCapabilitiesGate()
        let refreshTask = Task { await h.app.refresh() }
        await h.api.waitForCapabilities()

        // Receipts account must stop immediately before capabilities finishes.
        XCTAssertNil(h.tokens.base.load())
        XCTAssertEqual(h.tokens.base.loadRollbackQuarantine().map(\.credential.token), ["hdt1.synthetic-receipt-live"])
        h.app.presence.handle(.exited)
        let whileHeld = await h.reporterAPI.calls
        XCTAssertTrue(whileHeld.isEmpty)

        await h.api.setCapabilitiesError(URLError(.cannotConnectToHost))
        await h.api.releaseCapabilities()
        await refreshTask.value
        XCTAssertNil(h.tokens.base.load())
        XCTAssertEqual(h.tokens.base.loadRollbackQuarantine().map(\.credential.token), ["hdt1.synthetic-receipt-live"])
        let afterFail = await h.reporterAPI.calls
        XCTAssertTrue(afterFail.isEmpty)

        // Cold start of a presence-only phone: transient capabilities failure keeps the token active (not quarantined)
        // and paused; the next successful refresh confirms 0.133.0 and reports once with the same bearer and no rotation.
        let coldToken = Self.storedToken("hdt1.synthetic-cold-fail", tokenID: "slot-cf")
        let cold = try await makeHarness(token: coldToken, enabled: true, connect: false)
        await cold.api.armCapabilitiesGate()
        let coldConnect = Task { await cold.app.connect() }
        await cold.api.waitForCapabilities()
        cold.app.presence.handle(.exited)
        let coldWhileHeld = await cold.reporterAPI.calls
        XCTAssertTrue(coldWhileHeld.isEmpty, "Unknown cold-start account must not send a place while waiting")

        await cold.api.setCapabilitiesError(URLError(.cannotConnectToHost))
        await cold.api.releaseCapabilities()
        await coldConnect.value
        XCTAssertEqual(cold.tokens.base.load()?.credential.token, "hdt1.synthetic-cold-fail")
        XCTAssertTrue(cold.tokens.base.loadRollbackQuarantine().isEmpty)
        cold.app.presence.handle(.exited)
        let coldAfterFail = await cold.reporterAPI.calls
        XCTAssertTrue(coldAfterFail.isEmpty, "Reporting must stay paused after transient capabilities failure")

        await cold.api.setCapabilities(Self.presenceOnlyCapabilities)
        await cold.reporterAPI.resetSignal()
        cold.location.stateAnswer = .away
        await cold.app.connect()
        await cold.reporterAPI.waitForReport()
        let coldReports = await cold.reporterAPI.calls
        XCTAssertEqual(coldReports.map(\.state), [.away])
        XCTAssertEqual(coldReports.first?.target.credential.token, "hdt1.synthetic-cold-fail")
        let coldExchanges = await cold.pairingAPI.exchangeCalls
        XCTAssertTrue(coldExchanges.isEmpty, "Recovery after transient cold-start failure must not rotate")

        // Cold start with a token carrying more than presence.report keeps today's quarantine on failure.
        let coldMultiToken = Self.storedToken(
            "hdt1.synthetic-cold-multi", tokenID: "slot-cm",
            owner: "budget-owner", ownerKey: poForeignOwnerKey, scope: .receipts,
            permissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue]
        )
        let coldMulti = try await makeHarness(token: coldMultiToken, enabled: true, connect: false)
        await coldMulti.api.armCapabilitiesGate()
        let coldMultiConnect = Task { await coldMulti.app.connect() }
        await coldMulti.api.waitForCapabilities()
        await coldMulti.api.setCapabilitiesError(URLError(.cannotConnectToHost))
        await coldMulti.api.releaseCapabilities()
        await coldMultiConnect.value
        XCTAssertNil(coldMulti.tokens.base.load())
        XCTAssertEqual(coldMulti.tokens.base.loadRollbackQuarantine().map(\.credential.token), ["hdt1.synthetic-cold-multi"])

        // Cold start of a paired presence-only phone pauses while waiting on capabilities, then reports exactly once
        // after 0.133.0 is confirmed.
        let wakeToken = Self.storedToken("hdt1.synthetic-wake", tokenID: "slot-wake")
        let wake = try await makeHarness(token: wakeToken, enabled: true, connect: false)
        await wake.api.armCapabilitiesGate()
        let wakeConnect = Task { await wake.app.connect() }
        await wake.api.waitForCapabilities()
        wake.app.presence.handle(.exited)
        let wakeWhileHeld = await wake.reporterAPI.calls
        XCTAssertTrue(wakeWhileHeld.isEmpty, "Reporting must stay paused until 0.133.0 is confirmed")

        await wake.reporterAPI.resetSignal()
        wake.location.stateAnswer = .away
        await wake.api.releaseCapabilities()
        await wakeConnect.value
        await wake.reporterAPI.waitForReport()
        let wakeReports = await wake.reporterAPI.calls
        XCTAssertEqual(wakeReports.map(\.state), [.away])
        XCTAssertEqual(wakeReports.count, 1)
    }

    func testFormerDelegateLateReboundRotationIsRevokedOnSignOutAndSwitch() async throws {
        let formerToken = Self.storedToken(
            "hdt1.synthetic-former-late", tokenID: "slot-fl",
            actor: "alice", owner: "former-owner", ownerKey: poForeignOwnerKey,
            scope: .device, permissions: [Permission.budgetView.rawValue, Permission.presenceReport.rawValue]
        )

        // Sign-out while former-delegate re-bound rotation is in flight.
        let outH = try await makeHarness(
            actor: "alice",
            capabilities: Capabilities(user: "alice", installation: [.presenceReport]),
            token: formerToken,
            enabled: true
        )
        await outH.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-fl-out", tokenID: "slot-fl",
                                         actor: "alice", owner: "alice", ownerKey: poOwnerKey,
                                         scope: .receipts, permissions: [Permission.presenceReport.rawValue])),
        ])
        await outH.pairingAPI.armExchangeGate()
        await outH.pairingAPI.resetRevokeFinished()
        let outPair = Task { try? await outH.app.pairReceiptsByExchange() }
        await outH.pairingAPI.waitForExchange()
        _ = await outH.app.signOut()
        await outH.pairingAPI.releaseExchange()
        await outPair.value
        await outH.pairingAPI.waitForRevokeFinished()
        XCTAssertNil(outH.tokens.base.load())
        let outRevoked = await outH.pairingAPI.revokedTokens
        XCTAssertTrue(outRevoked.contains("hdt1.synthetic-fl-out"))

        // Account switch while former-delegate re-bound rotation is in flight.
        let switchH = try await makeHarness(
            actor: "alice",
            capabilities: Capabilities(user: "alice", installation: [.presenceReport]),
            token: formerToken,
            enabled: true
        )
        await switchH.pairingAPI.enqueue([
            .success(Self.exchangedToken("hdt1.synthetic-fl-switch", tokenID: "slot-fl",
                                         actor: "alice", owner: "alice", ownerKey: poOwnerKey,
                                         scope: .receipts, permissions: [Permission.presenceReport.rawValue])),
        ])
        await switchH.pairingAPI.armExchangeGate()
        await switchH.pairingAPI.resetRevokeFinished()
        let switchPair = Task { try? await switchH.app.pairReceiptsByExchange() }
        await switchH.pairingAPI.waitForExchange()
        await switchH.api.setCapabilities(Capabilities(user: "bob", installation: []))
        await switchH.app.login(user: "bob", password: "pw")
        await switchH.pairingAPI.releaseExchange()
        await switchPair.value
        await switchH.pairingAPI.waitForRevokeFinished()
        XCTAssertEqual(switchH.session.currentSnapshot()?.actor, "bob")
        XCTAssertNil(switchH.tokens.base.load())
        let switchRevoked = await switchH.pairingAPI.revokedTokens
        XCTAssertTrue(switchRevoked.contains("hdt1.synthetic-fl-switch"))
    }

    func testOptOutPendingRunsDropEvenAfterAccountGainsReceiptsGrant() async throws {
        let ended = Self.storedToken("hdt1.synthetic-ended-gain", tokenID: "slot-eg", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")), // initial renewal
            .failure(.http(status: 503, code: "auth_unavailable")), // offline opt-out drop
            .success(Self.exchangedToken("hdt1.synthetic-eg-unexpected", tokenID: "slot-eg-2",
                                         owner: "budget-owner", ownerKey: poForeignOwnerKey, scope: .receipts,
                                         permissions: [Permission.budgetReceiptsAdd.rawValue])), // 200 on drop after grant gain
            .success(Self.exchangedToken("hdt1.synthetic-eg-paired", tokenID: "slot-eg-3",
                                         owner: "budget-owner", ownerKey: poForeignOwnerKey, scope: .receipts,
                                         permissions: [Permission.budgetReceiptsAdd.rawValue])), // ordinary pairing after drop
        ])
        await h.app.connect()
        await h.pairingAPI.resetExchangeFinished()
        h.app.setPresenceEnabled(false)
        await h.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(h.app.receiptPairing)
        XCTAssertEqual(h.tokens.base.load()?.optOutPending, true)

        // Account now gains receipts; foreground must send the 0.133.0 drop first, revoke the 200, clear prior, then pair.
        await h.api.setFeatures(Self.baseWithExchangeFeatures)
        await h.api.setCapabilities(Self.receiptsOnlyCapabilities)
        await h.pairingAPI.resetRevokeFinished()
        h.tokens.resetSignals()
        h.app.enterForeground()
        await h.pairingAPI.waitForRevokeFinished()
        await h.tokens.savedSignal.wait()

        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls.map(\.presenceOptIn), [true, false, false, false])
        XCTAssertEqual(calls[2].priorToken, "hdt1.synthetic-ended-gain")
        XCTAssertEqual(calls[2].contractVersion, PresenceOnlyExchangeContract.version)
        XCTAssertNil(calls[3].priorToken)
        let revoked = await h.pairingAPI.revokedTokens
        XCTAssertTrue(revoked.contains("hdt1.synthetic-eg-unexpected"))
        XCTAssertEqual(h.tokens.base.load()?.credential.token, "hdt1.synthetic-eg-paired")
    }

    func testPresenceOnlyRenewalForbiddenClearsOnceMarksRemovedAndCanReenable() async throws {
        let ended = Self.storedToken("hdt1.synthetic-ended-403", tokenID: "slot-e403", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([.failure(.http(status: 403, code: "budget_forbidden"))])
        await h.app.connect()

        XCTAssertNil(h.tokens.base.load())
        XCTAssertEqual(h.app.receiptPairing.status, .notPaired)
        XCTAssertTrue(h.app.presence.isRemoved)
        let callsAfterFirst = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(callsAfterFirst.count, 1)

        // Two foregrounds must not send another renewal request.
        h.app.enterForeground()
        await h.app.refresh()
        let callsAfterTwo = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(callsAfterTwo.count, 1)

        // Turning reporting off and on again clears removed and can re-enable.
        h.app.setPresenceEnabled(false)
        h.app.setPresenceEnabled(true)
        await h.app.setPresenceHome()
        XCTAssertTrue(h.app.presence.isEnabled)
        XCTAssertFalse(h.app.presence.isRemoved)
    }

    func testForegroundDropAfterFailedReenableStartsPendingFreshPair() async throws {
        let ended = Self.storedToken("hdt1.synthetic-fg-drop", tokenID: "slot-fg-drop", retired: true)
        let h = try await makeHarness(token: ended, enabled: true, connect: false)
        await h.pairingAPI.enqueue([
            .failure(.http(status: 503, code: "auth_unavailable")), // initial renewal
            .failure(.http(status: 503, code: "auth_unavailable")), // opt-out drop fails
            .failure(.http(status: 503, code: "auth_unavailable")), // drop on re-enable fails
            .failure(.http(status: 403, code: "budget_forbidden")), // drop on foreground succeeds
            .success(Self.exchangedToken("hdt1.synthetic-fg-fresh", tokenID: "slot-fg-fresh")),
        ])
        await h.app.connect()

        await h.pairingAPI.resetExchangeFinished()
        h.app.setPresenceEnabled(false)
        await h.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(h.app.receiptPairing)

        await h.pairingAPI.resetExchangeFinished()
        h.app.setPresenceEnabled(true)
        await h.app.setPresenceHome()
        await h.pairingAPI.waitForExchangeFinished()
        await waitUntilNotBusy(h.app.receiptPairing)
        XCTAssertEqual(h.tokens.base.load()?.optOutPending, true)

        h.tokens.resetSignals()
        h.app.enterForeground()
        await h.tokens.savedSignal.wait()
        XCTAssertEqual(h.tokens.base.load()?.credential.token, "hdt1.synthetic-fg-fresh")
        let calls = await h.pairingAPI.exchangeCalls
        XCTAssertEqual(calls.map(\.presenceOptIn), [true, false, false, false, true])
        XCTAssertNil(calls.last?.priorToken)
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
