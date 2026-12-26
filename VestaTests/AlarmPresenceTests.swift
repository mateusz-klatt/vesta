import CoreLocation
import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import Security
import UIKit
import os
import XCTest
@testable import Vesta

private enum PresenceFixture {
    static let origin = URL(string: "https://hestia.example")!
    static let otherOrigin = URL(string: "https://hestia.example:8443")!
    static let ownerKey = String(repeating: "p", count: 43)
    static let home = HomeLocation(latitude: 10.5, longitude: 20.25)
    static let credential = ReceiptDeviceToken(token: "presence-device-token", tokenID: "presence-token-id",
                                               expiresAt: .string("test-expiry"))
    static let target = PresenceReportTarget(origin: origin, credential: credential)
    static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!

    static let features = ServerFeatures(
        authContract: 2, features: [.capabilities, .deviceExchange, .budgetNativeRead], qrOrigin: nil, isLegacy: false
    )

    static let ownerPermissions: Set<Permission> = [
        .budgetView, .budgetEdit, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch,
    ]

    static func capabilities(presence: Bool, user: String = "owner") -> Capabilities {
        Capabilities(
            user: user,
            installation: presence ? [.presenceReport] : [],
            ownBudget: .init(permissions: ownerPermissions, canView: true, canUseReceipts: true, canManageDevices: true),
            householdAvailable: true
        )
    }

    static let devicePermissions: [Permission] = [
        .budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch,
    ]

    static func token(presence: Bool, credential: ReceiptDeviceToken = credential) -> StoredReceiptDeviceToken {
        let issued = (devicePermissions + (presence ? [.presenceReport] : [])).map(\.rawValue)
        return StoredReceiptDeviceToken(
            server: origin, provenance: .exchanged, actor: "owner", owner: "owner", ownerKey: ownerKey,
            issuedPermissions: issued, lastUsableCeiling: devicePermissions.map(\.rawValue), deviceScope: .device,
            credential: credential
        )
    }
}

// MARK: - Fakes

@MainActor
private final class FakePresenceLocation: PresenceLocationProviding {
    var authorization: PresenceLocationAuthorization
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?
    var fix: Result<HomeLocation, PresenceLocationError> = .success(PresenceFixture.home)
    /// When set, `requestState()` answers immediately like CoreLocation's delegate would.
    var answer: ReportedPresence?
    private(set) var whenInUseRequests = 0
    private(set) var alwaysRequests = 0
    private(set) var stateRequests = 0
    private(set) var monitored: (home: HomeLocation, radius: Double)?
    private(set) var stopCount = 0
    private(set) var startCount = 0
    var monitoredHome: HomeLocation? { monitored?.home }

    init(authorization: PresenceLocationAuthorization = .always, alreadyMonitoring: HomeLocation? = nil) {
        self.authorization = authorization
        monitored = alreadyMonitoring.map { ($0, 150) }
    }

    func requestWhenInUse() { whenInUseRequests += 1 }
    func requestAlways() { alwaysRequests += 1 }
    var holdFix = false
    private(set) var heldFix: CheckedContinuation<Void, Never>?
    func releaseFix() {
        heldFix?.resume()
        heldFix = nil
    }
    func currentLocation() async throws -> HomeLocation {
        if holdFix { await withCheckedContinuation { heldFix = $0 } }
        return try fix.get()
    }
    func startMonitoring(home: HomeLocation, radius: Double) {
        startCount += 1
        monitored = (home, radius)
    }
    func stopMonitoring() {
        monitored = nil
        stopCount += 1
    }
    /// iOS refused the registration.
    func failMonitoring() {
        monitored = nil
        onEvent?(.monitoringFailed)
    }
    func requestState() {
        stateRequests += 1
        if let answer { onEvent?(.determined(answer)) }
    }
}

@MainActor
private final class FakeScheduler: PresenceRefreshScheduling {
    private(set) var retryIntervals: [TimeInterval?] = []
    var pendingReports: [Bool] { retryIntervals.map { $0 != nil } }
    var scheduled: Int { retryIntervals.count }
    private(set) var cancelled = 0
    func schedule(retryInterval: TimeInterval?) { retryIntervals.append(retryInterval) }
    func cancel() { cancelled += 1 }
}

@MainActor
final class FakeBackgroundTasks: PresenceBackgroundTaskRunning {
    enum Event: Equatable {
        case begin(UIBackgroundTaskIdentifier)
        case end(UIBackgroundTaskIdentifier)
    }

    private(set) var began: [UIBackgroundTaskIdentifier] = []
    private(set) var ended: [UIBackgroundTaskIdentifier] = []
    private(set) var events: [Event] = []
    private(set) var handlers: [UIBackgroundTaskIdentifier: @MainActor @Sendable () -> Void] = [:]
    var isInBackground = false
    var failNextBegin = false
    var expire: (@MainActor @Sendable () -> Void)? { began.last.flatMap { handlers[$0] } }

    func beginBackgroundTask(expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        if failNextBegin {
            failNextBegin = false
            return .invalid
        }
        let identifier = UIBackgroundTaskIdentifier(rawValue: began.count + 1)
        began.append(identifier)
        events.append(.begin(identifier))
        handlers[identifier] = expirationHandler
        return identifier
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        ended.append(identifier)
        events.append(.end(identifier))
    }
}

private final class FakeClock: Sendable {
    private let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

    var now: ContinuousClock.Instant { instant.withLock { $0 } }

    func advance(by duration: Duration) {
        instant.withLock { $0 = $0.advanced(by: duration) }
    }
}

private actor PresenceAPIRecorder: PresenceReportingAPI {
    private(set) var calls: [(state: ReportedPresence, target: PresenceReportTarget, timeout: TimeInterval)] = []
    private var failures: [PresenceReportFailure] = []
    private var holdNext = false
    private var gate: CheckedContinuation<Void, Never>?
    private var onCall: (@Sendable (Int) -> Void)?
    private(set) var cancelledCalls = 0

    var states: [ReportedPresence] { calls.map(\.state) }
    var targets: [PresenceReportTarget] { calls.map(\.target) }
    var timeouts: [TimeInterval] { calls.map(\.timeout) }
    var isHeld: Bool { gate != nil }

    func hold() { holdNext = true }
    func fail(with failures: [PresenceReportFailure]) { self.failures = failures }
    func setOnCall(_ handler: (@Sendable (Int) -> Void)?) { onCall = handler }

    func release() {
        gate?.resume()
        gate = nil
    }

    func reportPresence(
        _ state: ReportedPresence, to target: PresenceReportTarget, timeout: TimeInterval
    ) async throws -> AlarmPresenceResultWire {
        calls.append((state, target, timeout))
        let index = calls.count - 1
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        onCall?(index)
        if Task.isCancelled { cancelledCalls += 1 }
        if !failures.isEmpty { throw failures.removeFirst() }
        return AlarmPresenceResultWire(ok: true, deviceId: target.credential.tokenID,
                                       state: state == .home ? .home : .away, reportedAt: 1, effectiveArmed: false)
    }
}

/// A retry wait the test releases explicitly. Like `Task.sleep`, cancelling the waiting task throws `CancellationError`.
actor SleepGate {
    private(set) var waits: [Duration] = []
    private var gates: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var cancelled: Set<UUID> = []

    var pending: Int { gates.count }

    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        let id = UUID()
        waits.append(duration)
        defer { cancelled.remove(id) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancelled.remove(id) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    gates[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func releaseAll() {
        let held = gates
        gates = [:]
        for gate in held.values { gate.resume() }
    }

    func holdFirst(_ duration: Duration) async throws {
        try Task.checkCancellation()
        guard waits.isEmpty else { return }
        try await sleep(duration)
    }

    private func cancel(_ id: UUID) {
        if let gate = gates.removeValue(forKey: id) {
            gate.resume(throwing: CancellationError())
        } else {
            cancelled.insert(id)
        }
    }
}

private actor PresencePairingStub: DevicePairingAPI {
    private(set) var optIns: [Bool] = []
    private(set) var priors: [String?] = []
    private(set) var revoked: [String] = []
    private(set) var revokedTokens: [String] = []
    private let issuePresence: Bool
    private var holdNext = false
    private var holdNextRevoke = false
    private var nextError: DeviceExchangeError?
    private var errorQueue: [DeviceExchangeError] = []
    private var endedPriors: Set<String> = []
    private var failsNextRevoke = false
    private var gate: CheckedContinuation<Void, Never>?
    private var revokeGate: CheckedContinuation<Void, Never>?

    init(issuePresence: Bool) { self.issuePresence = issuePresence }

    var isHeld: Bool { gate != nil }
    var isRevokeHeld: Bool { revokeGate != nil }
    func hold() { holdNext = true }
    func holdRevoke() { holdNextRevoke = true }
    func failNext(with error: DeviceExchangeError) { nextError = error }
    func failQueue(with errors: [DeviceExchangeError]) { errorQueue = errors }
    func endPrior(_ token: String) { endedPriors.insert(token) }
    func failNextRevoke() { failsNextRevoke = true }
    func release() {
        holdNext = false
        gate?.resume()
        gate = nil
    }
    func releaseRevoke() {
        holdNextRevoke = false
        revokeGate?.resume()
        revokeGate = nil
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken, presenceOptIn: false)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        optIns.append(presenceOptIn)
        priors.append(priorToken?.token)
        let call = optIns.count
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        if let error = nextError {
            nextError = nil
            throw error
        }
        if !errorQueue.isEmpty {
            throw errorQueue.removeFirst()
        }
        if let prior = priorToken?.token, endedPriors.contains(prior) {
            throw DeviceExchangeError.http(status: 409, code: "device_token_prior_invalid")
        }
        let permissions = PresenceFixture.devicePermissions.map(\.rawValue)
            + (presenceOptIn && issuePresence ? [Permission.presenceReport.rawValue] : [])
        return ExchangedDeviceToken(
            credential: ReceiptDeviceToken(token: "fresh-token-\(call)",
                                           tokenID: priorToken?.tokenID ?? "fresh-token-id", expiresAt: .string("e")),
            scope: .device, actor: "owner", owner: "owner", ownerKey: PresenceFixture.ownerKey,
            issuedPermissions: permissions
        )
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {
        revoked.append(token.tokenID)
        revokedTokens.append(token.token)
        if holdNextRevoke {
            holdNextRevoke = false
            await withCheckedContinuation { revokeGate = $0 }
        }
        if failsNextRevoke {
            failsNextRevoke = false
            throw URLError(.notConnectedToInternet)
        }
    }
}

private final class PresenceTransport: ClientTransport, @unchecked Sendable {
    struct Record: Sendable {
        let method: HTTPRequest.Method
        let path: String?
        let authorization: String?
        let contract: String?
        let cookie: String?
        let hasBody: Bool
        let body: [String: String]
    }

    struct Reply: Sendable {
        let status: Int
        let json: String
        let retryAfter: String?

        init(status: Int = 200, json: String = "", retryAfter: String? = nil) {
            self.status = status
            self.json = json
            self.retryAfter = retryAfter
        }
    }

    private let lock = NSLock()
    private var recorded: [Record] = []
    private var replies: [Reply]
    private let fallback: Reply

    init(status: Int = 200, json: String = "", retryAfter: String? = nil) {
        let reply = Reply(status: status, json: json, retryAfter: retryAfter)
        replies = []
        fallback = reply
    }

    init(replies: [Reply]) {
        self.replies = replies
        fallback = replies.last ?? Reply()
    }

    var records: [Record] { lock.withLock { recorded } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var decoded: [String: String] = [:]
        if let body {
            let data = try await Data(collecting: body, upTo: 4096)
            decoded = try JSONDecoder().decode([String: String].self, from: data)
        }
        let record = Record(method: request.method, path: request.path, authorization: request.headerFields[.authorization],
                            contract: request.headerFields[PresenceFixture.contractHeader],
                            cookie: request.headerFields[.cookie], hasBody: body != nil, body: decoded)
        let reply: Reply = lock.withLock {
            recorded.append(record)
            return replies.isEmpty ? fallback : replies.removeFirst()
        }
        var response = HTTPResponse(status: .init(code: reply.status))
        response.headerFields[.contentType] = "application/json"
        if let retryAfter = reply.retryAfter { response.headerFields[HTTPField.Name("Retry-After")!] = retryAfter }
        return (response, HTTPBody(reply.json))
    }
}

private actor WithdrawalAPIStub: PresenceWithdrawingAPI {
    private(set) var targets: [PresenceReportTarget] = []
    private var response: CheckedContinuation<PresenceWithdrawalResult, any Error>?

    var isWaiting: Bool { response != nil }

    func withdrawPresence(from target: PresenceReportTarget) async throws -> PresenceWithdrawalResult {
        targets.append(target)
        return try await withCheckedThrowingContinuation { response = $0 }
    }

    func reply(_ result: Result<PresenceWithdrawalResult, any Error>) {
        let waiting = response
        response = nil
        waiting?.resume(with: result)
    }
}

@MainActor
final class PresenceWithdrawalTests: XCTestCase {
    private static let credential = ReceiptDeviceToken(
        token: "hdt1.synthetic-presence", tokenID: "test-phone", expiresAt: .string("test-expiry")
    )
    private static let kept = PresenceWithdrawalResult(
        ok: true, withdrawn: true, tokenRevoked: false, issuedPermissions: ["budget.view"]
    )
    private static let revoked = PresenceWithdrawalResult(
        ok: true, withdrawn: true, tokenRevoked: true, issuedPermissions: []
    )

    @MainActor
    private struct Phone {
        let defaults: UserDefaults
        let keychain = LockableKeychain()
        let tokens: MemoryDeviceTokenStore
        let session: CredentialSessionStore
        let pairing = PresencePairingStub(issuePresence: true)
        let reports = PresenceAPIRecorder()
        let location = FakePresenceLocation()
        let mock = MockHestiaAPI()

        init(token: StoredReceiptDeviceToken, allowsBudget: Bool = false,
             features: ServerFeatures = PresenceFixture.features) async throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.withdrawal.\(UUID())"))
            tokens = MemoryDeviceTokenStore(token)
            session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
            try session.commitAuthoritative(origin: PresenceFixture.origin, actor: "owner", token: "v2.test.session")
            let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
            store.isEnabled = true
            try store.saveHome(PresenceFixture.home)
            await mock.setFeatures(features)
            await mock.setCapabilities(allowsBudget ? PresenceFixture.capabilities(presence: true)
                : Capabilities(user: "owner", installation: [.presenceReport]))
        }

        var storedPresence: KeychainPresenceHomeStore {
            KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        }

        func makeApp(using api: any PresenceWithdrawingAPI, waits: SleepGate = SleepGate(),
                     store: KeychainPresenceHomeStore? = nil,
                     backgroundTasks: (any PresenceBackgroundTaskRunning)? = nil,
                     reportSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                     now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) -> AppState {
            let presence = PresenceReporter(api: reports, location: location, store: store ?? storedPresence,
                                            backgroundTasks: backgroundTasks, sleep: reportSleep, now: now)
            return AppState(api: mock, receiptPairing: ReceiptPairing(api: pairing, store: tokens,
                                                                     serverURL: { PresenceFixture.origin }),
                            sessionStore: session, events: { _ in AsyncStream { $0.finish() } }, presence: presence,
                            presenceWithdrawalAPI: api, presenceWithdrawalSleep: { try await waits.sleep($0) })
        }

        func launch(using api: any PresenceWithdrawingAPI, waits: SleepGate = SleepGate()) async -> AppState {
            let app = makeApp(using: api, waits: waits)
            await app.connect()
            return app
        }
    }

    private func token(_ permissions: [Permission], owner: String = "owner",
                       credential: ReceiptDeviceToken = PresenceWithdrawalTests.credential) -> StoredReceiptDeviceToken {
        StoredReceiptDeviceToken(server: PresenceFixture.origin, provenance: .exchanged, actor: "owner",
                                 owner: owner, ownerKey: PresenceFixture.ownerKey, issuedPermissions: permissions.map(\.rawValue),
                                 deviceScope: .device, credential: credential)
    }

    private func interruptedRotation(_ prior: StoredReceiptDeviceToken) -> RotationJournalRecord {
        .init(state: .outcomeUnknown, server: PresenceFixture.origin, capturedActor: "owner",
              expectedOwnerKey: prior.ownerKey, slotTokenID: prior.credential.tokenID, priorToken: prior)
    }

    private func waitForWithdrawalToFinish(_ task: Task<Void, Never>) async throws {
        var finished = false
        let join = Task { await task.value; finished = true }
        defer { join.cancel() }
        try await waitUntil("the withdrawal task to finish") { finished }
    }

    func testWithdrawUsesOnlyTheBoundBearerAndItsOwnContract() async throws {
        let reply = #"{"ok":true,"withdrawn":false,"token_revoked":false,"issued_permissions":["budget.view"]}"#
        let transport = PresenceTransport(json: reply)
        let target = PresenceReportTarget(origin: PresenceFixture.origin, credential: Self.credential)
        let result = try await APIClient(transport: transport).withdrawPresence(from: target)
        XCTAssertFalse(result.withdrawn)
        let request = try XCTUnwrap(transport.records.first)
        XCTAssertEqual(request.method, .delete)
        XCTAssertEqual(request.path, "/api/alarm/presence")
        XCTAssertEqual(request.authorization, "Bearer \(Self.credential.token)")
        XCTAssertEqual(request.contract, "0.101.0")
        XCTAssertNil(request.cookie)
        XCTAssertFalse(request.hasBody)
    }

    func testWithdrawMapsOnlyKnownRefusalsAndRetryAfter() async throws {
        let target = PresenceReportTarget(origin: PresenceFixture.origin, credential: Self.credential)
        let cases: [(Int, String, PresenceWithdrawalFailure)] = [
            (401, "device_token_revoked", .revoked), (401, "device_token_expired", .expired),
            (401, "device_token_invalid", .invalid), (401, "proxy_denied", .retryable(delay: nil)),
            (400, "contract_version_invalid", .unavailable),
            (403, "budget_forbidden", .unavailable), (404, "", .unavailable), (405, "", .unavailable),
            (403, "", .retryable(delay: nil)), (403, "proxy_denied", .retryable(delay: nil)),
            (429, "alarm_rate_limited", .retryable(delay: 23)), (503, "", .retryable(delay: nil)),
            (522, "", .retryable(delay: nil)),
        ]
        for (status, code, failure) in cases {
            let body = code.isEmpty ? "" : "{\"error\":\"\(code)\"}"
            let transport = PresenceTransport(status: status, json: body, retryAfter: "23")
            do {
                _ = try await APIClient(transport: transport).withdrawPresence(from: target)
                XCTFail("Expected failure for \(status) \(code)")
            } catch {
                XCTAssertEqual(error as? PresenceWithdrawalFailure, failure)
            }
        }
    }

    func testWithdrawRetriesMalformedOrContradictorySuccessResponses() async throws {
        let target = PresenceReportTarget(origin: PresenceFixture.origin, credential: Self.credential)
        let bodies = [
            "<html>Invalid response</html>",
            #"{"ok":false,"withdrawn":true,"token_revoked":false,"issued_permissions":["budget.view"]}"#,
            #"{"ok":true,"withdrawn":true,"token_revoked":false,"issued_permissions":[]}"#,
            #"{"ok":true,"withdrawn":true,"token_revoked":true,"issued_permissions":["budget.view"]}"#,
            #"{"ok":true,"withdrawn":true,"token_revoked":false,"issued_permissions":["presence.report"]}"#,
        ]
        for body in bodies {
            let api = APIClient(transport: PresenceTransport(json: body))
            do {
                _ = try await api.withdrawPresence(from: target)
                XCTFail("Expected rejection of \(body)")
            } catch {
                XCTAssertEqual(error as? PresenceWithdrawalFailure, .retryable(delay: nil), body)
            }
        }
    }

    func testWithdrawRejectsNonpositiveRetryAfterAndCapsLargeHeaders() async throws {
        let target = PresenceReportTarget(origin: PresenceFixture.origin, credential: Self.credential)
        let cases: [(String, TimeInterval?)] = [
            ("0", nil), ("Sun, 06 Nov 1994 08:49:37 GMT", nil),
            ("2147483647", 300), ("Fri, 01 Jan 2100 00:00:00 GMT", 300),
        ]
        for (header, expected) in cases {
            let transport = PresenceTransport(status: 429, retryAfter: header)
            do {
                _ = try await APIClient(transport: transport).withdrawPresence(from: target)
                XCTFail("Expected a rate-limit failure")
            } catch {
                XCTAssertEqual(error as? PresenceWithdrawalFailure, .retryable(delay: expected))
            }
        }
    }

    func testLastPermissionRevokesTheToken() async throws {
        for result: Result<PresenceWithdrawalResult, any Error> in [.success(Self.revoked), .failure(PresenceWithdrawalFailure.revoked)] {
            let phone = try await Phone(token: token([.presenceReport]))
            let api = WithdrawalAPIStub()
            let app = await phone.launch(using: api)
            app.setPresenceEnabled(false)
            try await waitUntil("withdrawal sent") { await api.isWaiting }
            await api.reply(result)
            try await waitUntil("credential removed") { phone.tokens.load() == nil && app.presence.pendingWithdrawal == nil }
            XCTAssertEqual(app.receiptPairing.status, .pairAgain)
            let exchanges = await phone.pairing.optIns
            let revocations = await phone.pairing.revokedTokens
            XCTAssertTrue(exchanges.isEmpty)
            XCTAssertTrue(revocations.isEmpty)
        }
    }

    func testRemainingPermissionKeepsTheSameBearer() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential), allowsBudget: true)
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        XCTAssertEqual(phone.location.monitoredHome, PresenceFixture.home)
        let stops = phone.location.stopCount
        app.setPresenceEnabled(false)
        XCTAssertEqual(phone.location.stopCount, stops + 1)
        XCTAssertNil(phone.location.monitoredHome)
        phone.location.onEvent?(.exited)
        XCTAssertNil(app.presence.unsentState)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal sent") { await api.isWaiting }
        let budget = try XCTUnwrap(app.makeBudgetStore())
        let budgetAPI = try XCTUnwrap(app.budgetAPI)
        await budget.load()
        XCTAssertEqual(budget.state, .loaded)
        let statusBefore = try await budgetAPI.status()
        await api.reply(.success(Self.kept))
        try await waitUntil("withdrawal settled") { app.presence.pendingWithdrawal == nil }
        XCTAssertFalse(budget.isCleared)
        await budget.refresh()
        XCTAssertEqual(budget.state, .loaded)
        let statusAfter = try await budgetAPI.status()
        XCTAssertEqual(statusAfter.dataAsOf, statusBefore.dataAsOf)
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertEqual(phone.tokens.load()?.credential, Self.credential)
        XCTAssertEqual(phone.tokens.load()?.issuedPermissions, ["budget.view"])
        XCTAssertEqual(phone.tokens.load()?.lastUsableCeiling, ["budget.view"])
        let targets = await api.targets
        XCTAssertEqual(targets.map(\.credential), [Self.credential])
        let reports = await phone.reports.states
        XCTAssertTrue(reports.isEmpty)
    }

    func testFailedWithdrawalWriteStopsReportingAndFallsBackToRotation() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential), allowsBudget: true)
        let api = WithdrawalAPIStub()
        let reportWaits = SleepGate()
        let clock = FakeClock()
        let app = phone.makeApp(using: api, reportSleep: { try await reportWaits.sleep($0) }, now: { clock.now })
        await app.connect()
        XCTAssertEqual(phone.location.monitoredHome, PresenceFixture.home)
        let stops = phone.location.stopCount
        await phone.reports.fail(with: [.retryable(delay: 300)])
        app.presence.enterForeground()
        phone.location.onEvent?(.entered)
        try await waitUntil("the foreground retry to start") { await reportWaits.pending == 1 }
        await phone.pairing.hold()
        await phone.pairing.failNext(with: .http(status: 503, code: nil))
        phone.keychain.failWrites = true

        app.setPresenceEnabled(false)
        phone.keychain.failWrites = false

        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertFalse(app.presence.hasHome)
        XCTAssertEqual(phone.location.stopCount, stops + 1)
        XCTAssertNil(phone.location.monitoredHome)
        XCTAssertNil(phone.storedPresence.loadHome())
        phone.location.onEvent?(.exited)
        XCTAssertNil(app.presence.unsentState)
        try await waitUntil("failed withdrawal write to cancel the report timer") { await reportWaits.pending == 0 }
        try await waitUntil("legacy unenrollment rotation") { await phone.pairing.isHeld }
        let reports = await phone.reports.states
        let withdrawals = await api.targets
        let optIns = await phone.pairing.optIns
        XCTAssertEqual(reports, [.home])
        XCTAssertTrue(withdrawals.isEmpty)
        XCTAssertEqual(optIns, [false])
        await phone.pairing.release()
        try await waitUntil("the failed legacy rotation to finish") { !app.receiptPairing.isBusy }
        XCTAssertEqual(phone.tokens.load()?.credential, Self.credential)

        await app.refresh()

        XCTAssertEqual(phone.tokens.load()?.issuedPermissions?.contains("presence.report"), false)
        let retriedOptIns = await phone.pairing.optIns
        XCTAssertEqual(retriedOptIns, [false, false])
    }

    func testOptOutCancelsTheForegroundReportTimerAndWithdrawsTheRecoveredBearer() async throws {
        let prior = PresenceFixture.token(presence: true, credential: Self.credential)
        let phone = try await Phone(token: prior, allowsBudget: true)
        let api = WithdrawalAPIStub()
        let withdrawalWaits = SleepGate()
        let reportWaits = SleepGate()
        let clock = FakeClock()
        let app = phone.makeApp(using: api, waits: withdrawalWaits,
                                reportSleep: { try await reportWaits.sleep($0) }, now: { clock.now })
        await app.connect()
        await phone.reports.fail(with: [.retryable(delay: 300)])
        app.presence.enterForeground()
        phone.location.onEvent?(.exited)
        try await waitUntil("the foreground report timer to start") { await reportWaits.pending == 1 }

        app.setPresenceEnabled(false)
        let pending = try XCTUnwrap(app.presence.pendingWithdrawal)
        try await waitUntil("opt-out to cancel the report timer") { await reportWaits.pending == 0 }
        try await waitUntil("withdrawal on the original bearer") { await api.isWaiting }

        let replacement = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.synthetic-recovered", tokenID: prior.credential.tokenID, expiresAt: .string("test-expiry")
        ))
        try phone.tokens.saveRotationJournal([interruptedRotation(prior).transitioning(to: .replaced, replacement: replacement)])
        app.receiptPairing.refreshStatus()
        app.presence.enterForeground()
        phone.location.onEvent?(.entered)

        XCTAssertEqual(phone.tokens.load(), replacement)
        XCTAssertEqual(app.presence.pendingWithdrawal, pending)
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertNil(app.presence.unsentState)
        await api.reply(.success(Self.kept))
        try await waitUntil("the stale withdrawal reply to back off") { await withdrawalWaits.pending == 1 }
        let delays = await withdrawalWaits.waits
        XCTAssertEqual(delays, [.seconds(5)])
        await withdrawalWaits.releaseAll()
        try await waitUntil("withdrawal on the recovered bearer") { await api.isWaiting }
        let targets = await api.targets
        XCTAssertEqual(targets.map(\.credential), [prior.credential, replacement.credential])
        await api.reply(.success(Self.kept))
        try await waitUntil("the recovered bearer to lose presence") { app.presence.pendingWithdrawal == nil }
        XCTAssertEqual(phone.tokens.load()?.issuedPermissions, ["budget.view"])
        let reportStates = await phone.reports.states
        XCTAssertEqual(reportStates, [.away])
    }

    func testRecoveringARotationPreservesASameSlotManagerWithdrawal() async throws {
        let prior = PresenceFixture.token(presence: true, credential: Self.credential)
        let replacement = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.synthetic-recovered", tokenID: prior.credential.tokenID, expiresAt: .string("test-expiry")
        ))
        let record = interruptedRotation(prior).transitioning(to: .replaced, replacement: replacement)
        let binding = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")

        for recoverDuringExchange in [false, true] {
            let phone = try await Phone(token: prior, allowsBudget: true)
            let app = await phone.launch(using: WithdrawalAPIStub())
            app.presence.recordWithdrawal(of: prior.credential.tokenID, for: binding)
            try phone.tokens.saveRotationJournal([record])

            if recoverDuringExchange {
                let failure = DeviceExchangeError.http(status: 503, code: nil)
                await phone.pairing.failNext(with: failure)
                do {
                    _ = try await app.pairReceiptsByExchange()
                    XCTFail("The new exchange should fail after recovering the installed bearer")
                } catch {
                    XCTAssertEqual(error as? DeviceExchangeError, failure)
                }
            } else {
                app.receiptPairing.refreshStatus()
            }

            XCTAssertEqual(phone.tokens.load(), replacement)
            XCTAssertTrue(app.presence.isWithdrawn(prior.credential.tokenID, for: binding))
            app.presence.enterForeground()
            phone.location.onEvent?(.exited)
            let reports = await phone.reports.states
            XCTAssertTrue(reports.isEmpty)
        }
    }

    func testWithdrawalCanBeRetriedAfterFailedConsentCleanup() async throws {
        let phone = try await Phone(token: token([.presenceReport]))
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        phone.keychain.failWrites = true
        phone.keychain.failDeletes = true
        // The legacy opt-out path is used when the device credential cannot be read.
        app.presence.setEnabled(false)
        XCTAssertTrue(phone.defaults.bool(forKey: KeychainPresenceHomeStore.optedOutKey))
        phone.keychain.failWrites = false

        app.setPresenceEnabled(false)

        let pending = try XCTUnwrap(app.presence.pendingWithdrawal)
        try await waitUntil("retried withdrawal sent") { await api.isWaiting }
        await app.refresh()
        XCTAssertEqual(app.presence.pendingWithdrawal, pending)
        XCTAssertEqual(phone.storedPresence.record.pendingWithdrawal, pending)
        await api.reply(.success(Self.revoked))
        try await waitUntil("retried withdrawal settled") { app.presence.pendingWithdrawal == nil }
    }

    func testLostReplySurvivesRelaunchAndRepeatCompletesIt() async throws {
        let phone = try await Phone(token: token([.presenceReport, .budgetView]))
        let initial = WithdrawalAPIStub()
        let waits = SleepGate()
        var app: AppState? = await phone.launch(using: initial, waits: waits)
        app?.setPresenceEnabled(false)
        XCTAssertNil(phone.keychain.item(service: KeychainPresenceHomeStore.service,
                                         account: KeychainPresenceHomeStore.homeAccount))
        try await waitUntil("withdrawal sent") { await initial.isWaiting }
        await initial.reply(.failure(URLError(.networkConnectionLost)))
        try await waitUntil("retry scheduled") { await waits.pending == 1 }
        app = nil
        await waits.releaseAll()
        XCTAssertFalse(phone.storedPresence.isEnabled)
        XCTAssertNil(phone.storedPresence.record.consentID)
        XCTAssertNil(phone.storedPresence.record.account)
        XCTAssertNotNil(phone.storedPresence.record.pendingWithdrawal)

        let repeatAPI = WithdrawalAPIStub()
        let relaunched = await phone.launch(using: repeatAPI)
        XCTAssertNil(phone.storedPresence.loadHome())
        XCTAssertFalse(relaunched.presence.hasHome)
        try await waitUntil("repeat sent") { await repeatAPI.isWaiting }
        await repeatAPI.reply(.success(.init(ok: true, withdrawn: false, tokenRevoked: false,
                                             issuedPermissions: ["budget.view"])))
        try await waitUntil("durable withdrawal cleared") { relaunched.presence.pendingWithdrawal == nil }
        XCTAssertNil(phone.storedPresence.record.pendingWithdrawal)
        XCTAssertEqual(phone.tokens.load()?.credential, Self.credential)
        XCTAssertEqual(phone.tokens.load()?.issuedPermissions, ["budget.view"])
    }

    func testInvalidAfterRotationRetriesWithTheNewBearer() async throws {
        let phone = try await Phone(token: token([.presenceReport, .budgetView]))
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        app.setPresenceEnabled(false)
        try await waitUntil("original bearer in flight") { await api.isWaiting }
        let newer = ReceiptDeviceToken(token: "hdt1.synthetic-rotated", tokenID: Self.credential.tokenID,
                                       expiresAt: .string("test-expiry"))
        try phone.tokens.save(token([.presenceReport, .budgetView], credential: newer))
        await api.reply(.failure(PresenceWithdrawalFailure.invalid))
        try await waitUntil("backoff before retrying with the new bearer") { await waits.pending == 1 }
        await waits.releaseAll()
        try await waitUntil("new bearer in flight") { await api.isWaiting }
        let targets = await api.targets
        XCTAssertEqual(targets.map(\.credential), [Self.credential, newer])
        await api.reply(.success(Self.kept))
        try await waitUntil("new bearer narrowed") { app.presence.pendingWithdrawal == nil }
        XCTAssertEqual(phone.tokens.load()?.credential, newer)
    }

    func testRateLimitPersistsTheRetryWindowAndDefersForegroundRetry() async throws {
        let phone = try await Phone(token: token([.presenceReport, .budgetView]))
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal sent") { await api.isWaiting }
        await api.reply(.failure(PresenceWithdrawalFailure.retryable(delay: 23)))
        try await waitUntil("rate-limit wait") { await waits.pending == 1 }
        let durations = await waits.waits
        XCTAssertEqual(durations, [.seconds(23)])
        XCTAssertNotNil(phone.storedPresence.record.pendingWithdrawal?.retryAfter)
        await app.refresh()
        let before = await api.targets
        XCTAssertEqual(before.count, 1)
        await waits.releaseAll()
        try await waitUntil("withdrawal retried") { await api.isWaiting }
        await api.reply(.success(Self.kept))
        try await waitUntil("withdrawal settled") { app.presence.pendingWithdrawal == nil }
    }

    func testRateLimitWaitsAtLeastTheDefaultBackoff() async throws {
        let phone = try await Phone(token: token([.presenceReport, .budgetView]))
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        app.setPresenceEnabled(false)
        let cases: [(TimeInterval, Duration)] = [(0, .seconds(5)), (1, .seconds(30)), (.infinity, .seconds(120)),
                                                  (.nan, .seconds(120)), (3_600, .seconds(300))]
        for (index, (delay, expected)) in cases.enumerated() {
            try await waitUntil("withdrawal attempt \(index + 1)") { await api.isWaiting }
            await api.reply(.failure(PresenceWithdrawalFailure.retryable(delay: delay)))
            try await waitUntil("retry sleep or an early send") {
                if await waits.pending == 1 { return true }
                return await api.isWaiting
            }
            let durations = await waits.waits
            XCTAssertEqual(durations.last, expected)
            let targets = await api.targets
            XCTAssertEqual(targets.count, index + 1)
            if durations.last != expected || targets.count != index + 1 {
                _ = await app.signOut()
                await waits.releaseAll()
                await api.reply(.success(Self.kept))
                return
            }
            await waits.releaseAll()
        }
        try await waitUntil("the final withdrawal") { await api.isWaiting }
        await api.reply(.success(Self.kept))
        try await waitUntil("withdrawal settled") { app.presence.pendingWithdrawal == nil }
    }

    func testRelaunchAndForegroundHonorTheStoredRetryWindowWithACap() async throws {
        let binding = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")
        for remaining in [TimeInterval(23), 3_600] {
            let phone = try await Phone(token: token([.presenceReport, .budgetView]))
            let api = WithdrawalAPIStub()
            let waits = SleepGate()
            let store = phone.storedPresence
            let deadline = Date(timeIntervalSinceNow: remaining)
            store.update { $0 = PresenceDeviceRecord(pendingWithdrawal: .init(id: UUID(), binding: binding, retryAfter: deadline)) }

            let relaunched = await phone.launch(using: api, waits: waits)
            try await waitUntil("the restored retry sleep") { await waits.pending == 1 }
            let durations = await waits.waits
            let duration = try XCTUnwrap(durations.first)
            if remaining > 300 {
                XCTAssertEqual(duration, .seconds(300))
            } else {
                XCTAssertGreaterThanOrEqual(duration, .seconds(deadline.timeIntervalSinceNow))
                XCTAssertLessThanOrEqual(duration, .seconds(remaining))
            }
            relaunched.enterBackground()
            relaunched.enterForeground()
            await relaunched.refresh()
            let foregroundWaits = await waits.waits
            let targets = await api.targets
            XCTAssertEqual(foregroundWaits, [duration])
            XCTAssertTrue(targets.isEmpty)
            await waits.releaseAll()
            try await waitUntil("withdrawal after the restored wait") { await api.isWaiting }
            await api.reply(.success(Self.kept))
            try await waitUntil("the restored withdrawal cleared") { phone.storedPresence.record.pendingWithdrawal == nil }
        }
    }

    func testOlderServerFallsBackToRotationWithoutOptIn() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential),
                                    allowsBudget: true)
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        app.setPresenceEnabled(false)
        try await waitUntil("compatibility request sent") { await api.isWaiting }
        await api.reply(.failure(PresenceWithdrawalFailure.unavailable))
        try await waitUntil("legacy rotation settled") {
            phone.tokens.load()?.issuedPermissions?.contains("presence.report") == false
        }
        let exchanges = await phone.pairing.optIns
        let priors = await phone.pairing.priors
        XCTAssertEqual(exchanges, [false])
        XCTAssertEqual(priors, [Self.credential.token])
        XCTAssertNil(app.presence.pendingWithdrawal)
        XCTAssertNil(phone.storedPresence.loadHome())
    }

    func testOlderServerRevokesAPresenceOnlyBearerEvenAfterTheGrantIsRemoved() async throws {
        for (status, json) in [(404, ""), (405, ""), (403, #"{"error":{"code":"budget_forbidden"}}"#)] {
            let phone = try await Phone(token: token([.presenceReport]))
            let transport = PresenceTransport(status: status, json: json)
            let app = await phone.launch(using: APIClient(transport: transport))
            await phone.mock.setCapabilities(Capabilities(user: "owner"))
            await app.refresh()
            XCTAssertNil(app.receiptPairing.presenceCredential(for: phone.session.currentSnapshot()))
            XCTAssertEqual(phone.tokens.load()?.credential, Self.credential)

            app.setPresenceEnabled(false)
            try await waitUntil("exact revocation after HTTP \(status)") {
                await phone.pairing.revokedTokens == [Self.credential.token]
            }
            XCTAssertEqual(transport.records.map(\.method), [.delete])
            let exchanges = await phone.pairing.optIns
            XCTAssertTrue(exchanges.isEmpty)
            XCTAssertNil(phone.tokens.load())
            try await waitUntil("the withdrawal to settle") { app.presence.pendingWithdrawal == nil }
        }
    }

    func testWithoutNegotiatedDeviceExchangeTheWithdrawalEndpointIsNeverCalled() async throws {
        let features = ServerFeatures(authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false)
        let active = token([.presenceReport])
        let phone = try await Phone(token: active, features: features)
        let api = WithdrawalAPIStub()
        let app = phone.makeApp(using: api)
        let binding = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")
        app.presence.beginWithdrawal(for: binding)
        await phone.mock.setHoldProbe()
        let connect = Task { await app.connect() }
        try await waitUntil("the feature probe to suspend") { await phone.mock.isProbeHeld }
        XCTAssertEqual(phone.tokens.load(), active)
        XCTAssertNotNil(app.presence.pendingWithdrawal)
        XCTAssertNil(app.presenceWithdrawalTask)
        await phone.mock.releaseProbe()
        await connect.value
        try await waitUntil("the unsupported withdrawal to clear") { app.presence.pendingWithdrawal == nil }

        // A feature rollback quarantines the active slot. Restore it to exercise the opt-out
        // gate with a bearer still installed.
        try phone.tokens.save(active)
        app.presence.setEnabled(true, for: binding)
        app.setPresenceEnabled(false)
        XCTAssertNil(app.presence.pendingWithdrawal)
        XCTAssertNil(app.presenceWithdrawalTask)
        XCTAssertFalse(app.presence.isEnabled)

        app.presence.beginWithdrawal(for: binding)
        app.enterForeground()
        let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)
        try await waitForWithdrawalToFinish(withdrawal)
        let targets = await api.targets
        XCTAssertTrue(targets.isEmpty)
        XCTAssertNil(app.presence.pendingWithdrawal)
    }

    func testExpiredOrInvalidUnchangedBearerAllowsAReplacementWithoutPresence() async throws {
        for failure: PresenceWithdrawalFailure in [.expired, .invalid] {
            let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential),
                                        allowsBudget: true)
            let api = WithdrawalAPIStub()
            let app = await phone.launch(using: api)
            app.setPresenceEnabled(false)
            try await waitUntil("withdrawal sent") { await api.isWaiting }
            await phone.pairing.failNext(with: .http(status: 409, code: "device_token_prior_invalid"))
            await api.reply(.failure(failure))
            try await waitUntil("a fresh bearer was installed") {
                app.presence.pendingWithdrawal == nil && phone.tokens.load()?.credential.tokenID == "fresh-token-id"
            }
            let optIns = await phone.pairing.optIns
            let priors = await phone.pairing.priors
            XCTAssertEqual(optIns, [false, false])
            XCTAssertEqual(priors, [Self.credential.token, nil])
        }
    }

    func testPairCompletesWhileWithdrawalIsInFlight() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential),
                                    allowsBudget: true)
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal in flight") { await api.isWaiting }
        let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)
        let paired = try await app.pairReceiptsByExchange()
        XCTAssertTrue(paired)
        XCTAssertNil(app.presence.pendingWithdrawal)
        let installed = try XCTUnwrap(phone.tokens.load())
        XCTAssertEqual(installed.issuedPermissions?.contains("presence.report"), false)
        await api.reply(.success(Self.revoked))
        try await waitForWithdrawalToFinish(withdrawal)
        XCTAssertEqual(phone.tokens.load(), installed)
        XCTAssertNil(phone.storedPresence.record.pendingWithdrawal)
        let optIns = await phone.pairing.optIns
        XCTAssertEqual(optIns, [false])
    }

    func testMissingBearerWithoutJournalEndsWithdrawal() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential),
                                    allowsBudget: true)
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal in flight") { await api.isWaiting }
        try phone.tokens.clear()
        await api.reply(.failure(PresenceWithdrawalFailure.invalid))
        try await waitUntil("backoff after the bearer disappears") { await waits.pending == 1 }
        await waits.releaseAll()
        try await waitUntil("withdrawal cleared") { app.presence.pendingWithdrawal == nil }
        await app.refresh()
        XCTAssertEqual(phone.tokens.load()?.credential.tokenID, "fresh-token-id")
    }

    func testUnpairCompletesWithdrawalWhenRevocationIsQueued() async throws {
        let phone = try await Phone(token: token([.presenceReport]))
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal in flight") { await api.isWaiting }
        let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)
        await phone.pairing.failNextRevoke()
        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        XCTAssertEqual(phone.tokens.pending.map(\.credential), [Self.credential])
        XCTAssertNil(phone.tokens.load())
        XCTAssertNil(phone.storedPresence.record.pendingWithdrawal)
        await api.reply(.failure(PresenceWithdrawalFailure.retryable(delay: 23)))
        try await waitForWithdrawalToFinish(withdrawal)
        XCTAssertEqual(phone.tokens.pending.map(\.credential), [Self.credential])
        XCTAssertNil(phone.tokens.load())
        XCTAssertNil(phone.storedPresence.record.pendingWithdrawal)
    }

    func testSignOutHidesPendingWithdrawalWhenKeychainCannotClearIt() async throws {
        let phone = try await Phone(token: token([.presenceReport]))
        let api = WithdrawalAPIStub()
        let store = phone.storedPresence
        let app = phone.makeApp(using: api, store: store)
        await app.connect()
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal in flight") { await api.isWaiting }
        let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)

        phone.keychain.failWrites = true
        phone.keychain.failDeletes = true
        let signedOut = await app.signOut()
        XCTAssertTrue(signedOut)
        XCTAssertTrue(phone.defaults.bool(forKey: KeychainPresenceHomeStore.optedOutKey))
        XCTAssertNil(store.record.pendingWithdrawal)
        XCTAssertNil(app.presence.pendingWithdrawal)
        await api.reply(.failure(PresenceWithdrawalFailure.retryable(delay: 23)))
        try await waitForWithdrawalToFinish(withdrawal)
        app.enterForeground()
        XCTAssertNil(app.presenceWithdrawalTask)
        XCTAssertNil(phone.storedPresence.record.pendingWithdrawal)
        XCTAssertNil(phone.tokens.load())
    }

    func testReporterHidesPendingWithdrawalWhenTheStoreStillReturnsIt() {
        let store = WritablePresenceStore()
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        let binding = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")
        reporter.beginWithdrawal(for: binding)
        XCTAssertNotNil(reporter.pendingWithdrawal)
        store.failWrites = true
        XCTAssertFalse(reporter.stop(clearingOptIn: true))
        XCTAssertNotNil(store.record.pendingWithdrawal)
        XCTAssertNil(reporter.pendingWithdrawal)
    }

    func testAccountChangeHidesPendingWithdrawalWhenRotationKeepsTheOldSlot() async throws {
        let active = token([.presenceReport])
        let phone = try await Phone(token: active)
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        app.setPresenceEnabled(false)
        try await waitUntil("the original account’s withdrawal") { await api.isWaiting }
        let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)

        // The journal reserves the old bearer, so the account switch cannot detach it.
        try phone.tokens.saveRotationJournal([interruptedRotation(active)])
        phone.keychain.failWrites = true
        phone.keychain.failDeletes = true
        await phone.mock.setCapabilities(Capabilities(user: "second", installation: [.presenceReport]))
        await app.login(user: "second", password: "synthetic-password")
        XCTAssertEqual(phone.session.currentSnapshot()?.actor, "second")
        XCTAssertNil(app.presence.pendingWithdrawal)
        await api.reply(.success(Self.revoked))
        try await waitForWithdrawalToFinish(withdrawal)
        XCTAssertEqual(phone.tokens.load(), active)
        XCTAssertNil(phone.storedPresence.record.pendingWithdrawal)
        let targets = await api.targets
        XCTAssertEqual(targets.map(\.credential), [Self.credential])
    }

    func testProtectedBearerRecoversRotationBeforeWithdrawalCanSend() async throws {
        let active = PresenceFixture.token(presence: true, credential: Self.credential)
        let phone = try await Phone(token: active, allowsBudget: true)
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        try phone.tokens.saveRotationJournal([interruptedRotation(active)])
        await phone.pairing.hold()

        app.setPresenceEnabled(false)
        try await waitUntil("journal recovery or a premature withdrawal") {
            if await phone.pairing.isHeld { return true }
            return await api.isWaiting
        }
        let recovering = await phone.pairing.isHeld
        let targets = await api.targets
        XCTAssertTrue(recovering)
        XCTAssertTrue(targets.isEmpty)
        await phone.pairing.release()
        await api.reply(.success(Self.kept))
        try await waitUntil("the recovered token to finish the opt-out") {
            phone.tokens.loadRotationJournal().isEmpty && app.presence.pendingWithdrawal == nil
        }
        XCTAssertEqual(phone.tokens.load()?.credential.tokenID, Self.credential.tokenID)
        XCTAssertEqual(phone.tokens.load()?.issuedPermissions?.contains("presence.report"), false)
        let priors = await phone.pairing.priors
        let optIns = await phone.pairing.optIns
        XCTAssertEqual(priors, [Self.credential.token])
        XCTAssertEqual(optIns, [false])
    }

    func testPresenceOnlyJournalRecoveryDoesNotRepeatOrIssueAFreshBearer() async throws {
        let forbidden = DeviceExchangeError.http(status: 403, code: "budget_forbidden")
        let invalid = DeviceExchangeError.http(status: 409, code: "device_token_prior_invalid")
        let cases: [([Permission], DeviceExchangeError)] = [
            ([.presenceReport], forbidden), ([.presenceReport, .budgetView], forbidden), ([.presenceReport], invalid),
        ]
        for (permissions, error) in cases {
            let active = token(permissions)
            let phone = try await Phone(token: active)
            let api = WithdrawalAPIStub()
            let waits = SleepGate()
            let app = await phone.launch(using: api, waits: waits)
            try phone.tokens.saveRotationJournal([interruptedRotation(active)])
            await phone.pairing.failNext(with: error)
            app.setPresenceEnabled(false)

            try await waitUntil("the presence-only opt-out to settle") {
                if await api.isWaiting { return true }
                if await waits.pending > 0 { return true }
                return app.presence.pendingWithdrawal == nil
            }
            XCTAssertNil(app.presence.pendingWithdrawal)
            XCTAssertTrue(phone.tokens.loadRotationJournal().isEmpty)
            XCTAssertNil(phone.tokens.load())
            let targets = await api.targets
            let sleeps = await waits.waits
            let priors = await phone.pairing.priors
            let revocations = await phone.pairing.revokedTokens
            XCTAssertTrue(targets.isEmpty)
            XCTAssertTrue(sleeps.isEmpty)
            XCTAssertEqual(priors, [Self.credential.token])
            XCTAssertEqual(revocations, error == forbidden ? [Self.credential.token] : [])
            await api.reply(.success(Self.revoked))
            await waits.releaseAll()
        }
    }

    func testDeniedWithdrawalRotationUsesGrantsForThePriorTokensLedger() async throws {
        let prior = token([.presenceReport, .budgetReceiptsAdd], owner: "ledger-owner")
        let phone = try await Phone(token: prior)
        let ownBudget = Capabilities.OwnBudget(permissions: [.budgetView], canView: true,
                                               canUseReceipts: false, canManageDevices: true)
        await phone.mock.setCapabilities(Capabilities(user: "owner", installation: [.presenceReport], ownBudget: ownBudget))
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        try phone.tokens.saveRotationJournal([interruptedRotation(prior)])
        await phone.pairing.failNext(with: .http(status: 403, code: "budget_forbidden"))

        app.setPresenceEnabled(false)
        try await assertDeniedWithdrawalRotationSettles(app, phone: phone, api: api, waits: waits)
        XCTAssertEqual(app.budgetAccess?.role, .owner)
    }

    func testDeniedWithdrawalRotationRefreshesStaleGrantsBeforeRevoking() async throws {
        let prior = PresenceFixture.token(presence: true, credential: Self.credential)
        let phone = try await Phone(token: prior, allowsBudget: true)
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        XCTAssertNotNil(app.budgetAPI)
        try phone.tokens.saveRotationJournal([interruptedRotation(prior)])
        await phone.mock.setCapabilities(Capabilities(user: "owner", installation: [.presenceReport]))
        await phone.pairing.failNext(with: .http(status: 403, code: "budget_forbidden"))

        app.setPresenceEnabled(false)
        try await assertDeniedWithdrawalRotationSettles(app, phone: phone, api: api, waits: waits)
        XCTAssertNil(app.budgetAccess)
    }

    func testReenablingWhileDeniedRotationRefreshesGrantsPreventsRevocation() async throws {
        let prior = PresenceFixture.token(presence: true, credential: Self.credential)
        let phone = try await Phone(token: prior, allowsBudget: true)
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        try phone.tokens.saveRotationJournal([interruptedRotation(prior)])
        await phone.pairing.failNext(with: .http(status: 403, code: "budget_forbidden"))
        await phone.mock.setCapabilities(Capabilities(user: "owner", installation: [.presenceReport]))
        await phone.mock.setHoldCapabilities()

        app.setPresenceEnabled(false)
        let task = try XCTUnwrap(app.presenceWithdrawalTask)
        try await waitUntil("the denied rotation to refresh grants or back off") {
            if await phone.mock.isCapabilitiesHeld { return true }
            return await waits.pending > 0
        }
        let isRefreshing = await phone.mock.isCapabilitiesHeld
        XCTAssertTrue(isRefreshing)
        app.setPresenceEnabled(true)
        await phone.mock.releaseCapabilities()
        await waits.releaseAll()
        try await waitForWithdrawalToFinish(task)
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertEqual(phone.tokens.load(), prior)
        XCTAssertEqual(phone.tokens.loadRotationJournal().map(\.priorToken), [prior])
        let revokedBearers = await phone.pairing.revokedTokens
        XCTAssertTrue(revokedBearers.isEmpty)
    }

    private func assertDeniedWithdrawalRotationSettles(
        _ app: AppState, phone: Phone, api: WithdrawalAPIStub, waits: SleepGate
    ) async throws {
        let task = try XCTUnwrap(app.presenceWithdrawalTask)
        try await waitUntil("the denied rotation to end or schedule a retry") {
            if app.presenceWithdrawalTask == nil { return true }
            if await api.isWaiting { return true }
            return await waits.pending > 0
        }
        XCTAssertNil(app.presence.pendingWithdrawal)
        XCTAssertNil(phone.tokens.load())
        XCTAssertTrue(phone.tokens.loadRotationJournal().isEmpty)
        let priorBearers = await phone.pairing.priors
        let revokedBearers = await phone.pairing.revokedTokens
        let withdrawals = await api.targets
        let retries = await waits.waits
        XCTAssertEqual(priorBearers, [Self.credential.token])
        XCTAssertEqual(revokedBearers, [Self.credential.token])
        XCTAssertTrue(withdrawals.isEmpty)
        XCTAssertTrue(retries.isEmpty)
        task.cancel()
        await waits.releaseAll()
        await api.reply(.success(Self.revoked))
    }

    func testSignOutWhileWithdrawalRecoversARotationDoesNotScheduleAnotherRetry() async throws {
        let active = token([.presenceReport])
        let phone = try await Phone(token: active)
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        try phone.tokens.saveRotationJournal([interruptedRotation(active)])
        try phone.tokens.clear()
        await phone.pairing.hold()
        await phone.pairing.failNext(with: .http(status: 403, code: "budget_forbidden"))
        // Seed the durable request as it would have been before the active item went missing.
        app.presence.beginWithdrawal(for: .init(origin: PresenceFixture.origin, actor: "owner"))
        app.setPresenceEnabled(false)
        try await waitUntil("the journal exchange in flight") { await phone.pairing.isHeld }
        let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)

        let signedOut = await app.signOut()
        XCTAssertTrue(signedOut)
        await phone.pairing.release()
        var finished = false
        let join = Task { await withdrawal.value; finished = true }
        defer { join.cancel() }
        try await waitUntil("the canceled withdrawal to finish or retry") {
            if finished { return true }
            return await waits.pending > 0
        }
        XCTAssertTrue(finished)
        XCTAssertNil(app.presence.pendingWithdrawal)
        let revocations = await phone.pairing.revokedTokens
        XCTAssertTrue(revocations.isEmpty)
        await waits.releaseAll()
    }

    func testScopeUpgradeProceedsDuringWithdrawalBackoff() async throws {
        let phone = try await Phone(token: token([.presenceReport, .budgetView]))
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal sent") { await api.isWaiting }
        await api.reply(.failure(PresenceWithdrawalFailure.retryable(delay: nil)))
        try await waitUntil("withdrawal backoff") { await waits.pending == 1 }
        await phone.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        XCTAssertNil(app.presence.pendingWithdrawal)
        XCTAssertEqual(phone.tokens.load()?.issuedPermissions?.contains("budget.receipts.add"), true)
        await waits.releaseAll()
    }

    func testKeepingTheBearerClosesReceiptReviewOpenedDuringWithdrawalBackoff() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential), allowsBudget: true)
        let api = WithdrawalAPIStub()
        let waits = SleepGate()
        let app = await phone.launch(using: api, waits: waits)
        app.setPresenceEnabled(false)
        try await waitUntil("first withdrawal sent") { await api.isWaiting }
        await api.reply(.failure(PresenceWithdrawalFailure.retryable(delay: nil)))
        try await waitUntil("withdrawal backoff") { await waits.pending == 1 }
        let review = try XCTUnwrap(app.makeReceiptReviewStore())
        XCTAssertTrue(review.canMatchReceipts)

        await waits.releaseAll()
        try await waitUntil("withdrawal retried") { await api.isWaiting }
        await api.reply(.success(.init(ok: true, withdrawn: true, tokenRevoked: false,
                                      issuedPermissions: PresenceFixture.devicePermissions.map(\.rawValue))))
        try await waitUntil("withdrawal settled") { app.presence.pendingWithdrawal == nil }
        XCTAssertEqual(phone.tokens.load()?.credential, Self.credential)
        XCTAssertTrue(review.isCleared)
        let reopened = try XCTUnwrap(app.makeReceiptReviewStore())
        XCTAssertTrue(reopened.canMatchReceipts)
    }

    func testFailedCleanupAfterLosingPresenceGrantDoesNotSuppressUnenrollment() async throws {
        let phone = try await Phone(token: PresenceFixture.token(presence: true, credential: Self.credential), allowsBudget: true)
        let api = WithdrawalAPIStub()
        let store = phone.storedPresence
        let app = phone.makeApp(using: api, store: store)
        await app.connect()
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal sent") { await api.isWaiting }
        let task = try XCTUnwrap(app.presenceWithdrawalTask)
        app.setPresenceEnabled(true)
        XCTAssertNotNil(app.presence.reenrollAfterWithdrawal)
        await api.reply(.success(Self.kept))
        try await waitForWithdrawalToFinish(task)
        phone.keychain.failWrites = true
        phone.keychain.failDeletes = true
        await phone.mock.setCapabilities(PresenceFixture.capabilities(presence: false))

        await app.refresh()

        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertNil(store.record.reenrollAfterWithdrawal)
        XCTAssertNil(app.presence.reenrollAfterWithdrawal)
        XCTAssertEqual(phone.tokens.load()?.issuedPermissions?.contains("presence.report"), false)
        let optIns = await phone.pairing.optIns
        XCTAssertEqual(optIns, [false])
    }

    func testOptInReplacesThePossiblyWithdrawnBearerAndFencesItsReply() async throws {
        let phone = try await Phone(token: token([.presenceReport]))
        let api = WithdrawalAPIStub()
        let app = await phone.launch(using: api)
        app.setPresenceEnabled(false)
        try await waitUntil("withdrawal in flight") { await api.isWaiting }
        app.setPresenceEnabled(true)
        XCTAssertFalse(app.presence.hasHome)
        XCTAssertNotNil(app.presence.reenrollAfterWithdrawal)
        await phone.pairing.hold()
        let previousRequests = phone.location.stateRequests
        phone.location.answer = .away
        await app.setPresenceHome()
        try await waitUntil("the fresh enrollment to be in flight") { await phone.pairing.isHeld }
        app.presence.enterForeground(refreshLocation: true)
        XCTAssertEqual(phone.location.stateRequests, previousRequests)
        let reportsBeforeEnrollment = await phone.reports.states
        XCTAssertTrue(reportsBeforeEnrollment.isEmpty)
        let binding = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")
        app.presence.recordWithdrawal(of: Self.credential.tokenID, for: binding)
        await phone.pairing.release()
        try await waitUntil("new enrollment installed") {
            app.presence.reenrollAfterWithdrawal == nil && phone.tokens.load()?.credential.tokenID == "fresh-token-id"
        }
        try await waitUntil("fresh sample reported after re-enrollment") { app.presence.lastReported == .away }
        await api.reply(.success(Self.revoked))
        app.presence.enterForeground()
        app.presence.handle(.entered)
        try await waitUntil("report with the new enrollment") { app.presence.lastReported == .home }
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertNil(app.presence.pendingWithdrawal)
        XCTAssertEqual(phone.tokens.load()?.credential.tokenID, "fresh-token-id")
        let reports = await phone.reports.targets
        XCTAssertEqual(reports.map(\.credential.tokenID), ["fresh-token-id", "fresh-token-id"])
        let exchanges = await phone.pairing.optIns
        let priors = await phone.pairing.priors
        XCTAssertEqual(exchanges, [true])
        XCTAssertEqual(priors, [nil])
    }

    func testReenrollmentReportsAfterAnOverlappingUserRefresh() async throws {
        try await assertReenrollmentReports { _, app in
            await app.refresh()
        }
    }

    func testReenrollmentReportsAfterAnOverlappingForegroundRefresh() async throws {
        try await assertReenrollmentReports { phone, app in
            await phone.mock.setHoldCapabilities()
            app.enterForeground()
            try await waitUntil("the foreground capability check") { await phone.mock.isCapabilitiesHeld }
            // End this foreground visit so its follow-up sample cannot satisfy the assertion.
            app.enterBackground()
            await phone.mock.releaseCapabilities()
        }
    }

    func testReenrollmentReportsWhenCapabilitiesChangeDuringBearerCleanup() async throws {
        try await assertReenrollmentReports { phone, app in
            await phone.pairing.holdRevoke()
            await phone.pairing.release()
            try await waitUntil("revocation of the previous bearer") { await phone.pairing.isRevokeHeld }
            XCTAssertEqual(phone.tokens.load()?.credential.tokenID, "fresh-token-id")
            // The replacement is installed while the exchange still awaits cleanup of the previous bearer.
            let changed = Capabilities(user: "owner", installation: [.presenceReport, .calendarView])
            XCTAssertNotEqual(app.capabilities, changed)
            await phone.mock.setCapabilities(changed)
            await app.refresh()
            XCTAssertEqual(app.capabilities, changed)
        }
    }

    private func assertReenrollmentReports(overlap: (Phone, AppState) async throws -> Void) async throws {
        let phone = try await Phone(token: token([.presenceReport]))
        let api = WithdrawalAPIStub()
        let app = phone.makeApp(using: api, backgroundTasks: FakeBackgroundTasks())
        await app.connect()
        app.setPresenceEnabled(false)
        do {
            try await waitUntil("withdrawal in flight") { await api.isWaiting }
            let withdrawal = try XCTUnwrap(app.presenceWithdrawalTask)
            app.setPresenceEnabled(true)
            await api.reply(.success(Self.revoked))
            try await waitForWithdrawalToFinish(withdrawal)

            await phone.pairing.hold()
            let previousRequests = phone.location.stateRequests
            phone.location.answer = .away
            await app.setPresenceHome()
            try await waitUntil("re-enrollment exchange in flight") { await phone.pairing.isHeld }
            XCTAssertEqual(phone.tokens.load()?.credential, Self.credential)
            let reportsBeforeInstall = await phone.reports.targets
            XCTAssertTrue(reportsBeforeInstall.isEmpty)

            try await overlap(phone, app)
            XCTAssertNotNil(app.presence.reenrollAfterWithdrawal)
            XCTAssertNil(app.presence.unsentState)
            XCTAssertEqual(phone.location.stateRequests, previousRequests)
            let reportsDuringExchange = await phone.reports.targets
            XCTAssertTrue(reportsDuringExchange.isEmpty)

            await phone.pairing.release()
            await phone.pairing.releaseRevoke()
            try await waitUntil("one report accepted on the replacement bearer") { app.presence.lastReported == .away }
            let replacement = try XCTUnwrap(phone.tokens.load()?.credential)
            XCTAssertNotEqual(replacement, Self.credential)
            XCTAssertNil(app.presence.reenrollAfterWithdrawal)
            XCTAssertEqual(phone.location.stateRequests, previousRequests + 1)
            let targets = await phone.reports.targets
            XCTAssertEqual(targets.map(\.credential), [replacement])
        } catch {
            await api.reply(.success(Self.revoked))
            await phone.mock.releaseCapabilities()
            await phone.pairing.release()
            await phone.pairing.releaseRevoke()
            throw error
        }
    }
}

private final class PresenceExchangeURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var bodies: [[String: Any]] = []
    nonisolated(unsafe) static var contracts: [String?] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let data: Data
            if let body = request.httpBody {
                data = body
            } else {
                let stream = try XCTUnwrap(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&chunk, maxLength: chunk.count)
                    if count <= 0 { break }
                    buffer.append(chunk, count: count)
                }
                data = buffer
            }
            Self.bodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]))
            Self.contracts.append(request.value(forHTTPHeaderField: "X-Hestia-Contract-Version"))
            let json = """
            {"token":"t","token_id":"id","scope":"device","actor":"owner","owner":"owner",
             "owner_key":"\(PresenceFixture.ownerKey)","issued_permissions":["presence.report"],
             "expires_at":"2027-02-21T18:00:00Z"}
            """
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                       headerFields: ["Content-Type": "application/json"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Reporter

@MainActor
final class AlarmPresenceTests: XCTestCase {
    private func makeReporter(
        enabled: Bool = true, home: HomeLocation? = PresenceFixture.home,
        location: any PresenceLocationProviding = FakePresenceLocation(),
        api: (any PresenceReportingAPI)? = PresenceAPIRecorder(),
        scheduler: FakeScheduler = FakeScheduler(),
        backgroundTasks: FakeBackgroundTasks = FakeBackgroundTasks(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try Task.checkCancellation() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) throws -> (PresenceReporter, MemoryPresenceHomeStore) {
        let store = MemoryPresenceHomeStore()
        store.isEnabled = enabled
        if let home { try store.saveHome(home) }
        let reporter = PresenceReporter(api: api, location: location, store: store, scheduler: scheduler,
                                        backgroundTasks: backgroundTasks, sleep: sleep, now: now)
        reporter.target = { PresenceFixture.target }
        reporter.isAllowed = { true }
        return (reporter, store)
    }

    func testOptInOffSendsNothingAndMonitorsNothing() async throws {
        let location = FakePresenceLocation()
        location.answer = .away
        let api = PresenceAPIRecorder()
        let (reporter, store) = try makeReporter(enabled: false, location: location, api: api)

        reporter.handle(.exited)
        reporter.handle(.entered)
        reporter.refresh()
        await reporter.backgroundRefresh()

        XCTAssertNil(location.monitored)
        XCTAssertEqual(location.stateRequests, 0)
        XCTAssertNil(store.loadHome(), "A home point left from an earlier opt-in is deleted")
        XCTAssertFalse(reporter.isMonitoringReady)
        let calls = await api.states
        XCTAssertEqual(calls, [])
    }

    func testRelaunchResumesMonitoringTheStoredHomeAt150Meters() throws {
        let location = FakePresenceLocation()
        let scheduler = FakeScheduler()
        let (reporter, _) = try makeReporter(location: location, scheduler: scheduler)
        XCTAssertTrue(reporter.isMonitoringReady)
        XCTAssertEqual(location.monitored?.home, PresenceFixture.home)
        XCTAssertEqual(location.monitored?.radius, 150)
        XCTAssertEqual(scheduler.scheduled, 1)
    }

    func testExitAndEntryPostAwayThenHomeToTheBoundTarget() async throws {
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(api: api)

        reporter.handle(.exited)
        try await waitUntil("away report") { await api.states == [.away] }
        try await waitUntil("idle") { reporter.lastReported == .away }
        reporter.handle(.entered)
        try await waitUntil("home report") { await api.states == [.away, .home] }
        try await waitUntil("home accepted") { reporter.lastReported == .home }
        let targets = await api.targets
        XCTAssertEqual(targets, [PresenceFixture.target, PresenceFixture.target])
    }

    func testForegroundRefreshReportsTheDeterminedState() async throws {
        let location = FakePresenceLocation()
        location.answer = .home
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(location: location, api: api)

        reporter.refresh()
        XCTAssertEqual(location.stateRequests, 1)
        try await waitUntil("foreground report") { await api.states == [.home] }

        // An undetermined region reports nothing.
        reporter.handle(.determined(nil))
        try await waitUntil("accepted") { reporter.lastReported == .home }
        let calls = await api.states
        XCTAssertEqual(calls, [.home])
    }

    func testBackgroundRefreshReportsReschedulesAndReturnsWithinItsBound() async throws {
        let location = FakePresenceLocation()
        location.answer = .away
        let api = PresenceAPIRecorder()
        let scheduler = FakeScheduler()
        let (reporter, _) = try makeReporter(location: location, api: api, scheduler: scheduler,
                                             sleep: { _ in try await Task.sleep(for: .milliseconds(20)) })

        await reporter.backgroundRefresh()
        let calls = await api.states
        XCTAssertEqual(calls, [.away])
        XCTAssertGreaterThanOrEqual(scheduler.scheduled, 2)

        // No answer from iOS: the wait stays bounded.
        location.answer = nil
        await reporter.backgroundRefresh()
        XCTAssertEqual(location.stateRequests, 2)
    }

    func testStatesSupersededWhileASendIsInFlightAreNeverSent() async throws {
        let api = PresenceAPIRecorder()
        await api.hold()
        let (reporter, _) = try makeReporter(api: api)

        reporter.handle(.exited)
        try await waitUntil("held send") { await api.isHeld }
        reporter.handle(.entered)
        reporter.handle(.exited)
        reporter.handle(.entered)
        await api.release()

        try await waitUntil("newest sent") { await api.states.count == 2 }
        try await waitUntil("idle") { reporter.lastReported == .home }
        let calls = await api.states
        XCTAssertEqual(calls, [.away, .home], "Only the newest pending state follows the in-flight one")
    }

    func testCrossingTakesAnAssertionBeforeTheDelegateReturnsAndEndsItOnSuccess() async throws {
        let manager = SlowRegionManager()
        let location = CoreLocationPresenceProvider(manager: manager)
        let api = PresenceAPIRecorder()
        let assertions = FakeBackgroundTasks()
        await api.hold()
        let (reporter, _) = try makeReporter(location: location, api: api, backgroundTasks: assertions)
        let region = try XCTUnwrap(manager.requested.first)

        location.locationManager(manager, didEnterRegion: region)
        XCTAssertEqual(assertions.began.count, 1)
        XCTAssertTrue(assertions.ended.isEmpty)
        let expire = try XCTUnwrap(assertions.expire)
        try await waitUntil("held report") { await api.isHeld }
        XCTAssertTrue(assertions.ended.isEmpty)
        await api.release()
        try await waitUntil("assertion ended") { assertions.ended == assertions.began }
        XCTAssertEqual(reporter.lastReported, .home)
        expire()
        XCTAssertEqual(assertions.ended, assertions.began)
    }

    func testRefusedFirstBackgroundAssertionLeavesPlacePendingAndTheNextCrossingTriesAgain() async throws {
        let api = PresenceAPIRecorder()
        let assertions = FakeBackgroundTasks()
        let scheduler = FakeScheduler()
        let (reporter, _) = try makeReporter(api: api, scheduler: scheduler, backgroundTasks: assertions)
        assertions.failNextBegin = true

        reporter.handle(.entered)
        XCTAssertEqual(reporter.unsentState, .home)
        XCTAssertTrue(assertions.began.isEmpty)
        XCTAssertEqual(scheduler.retryIntervals.last, PresenceReporter.pendingRefreshIntervals[0])

        reporter.handle(.entered)
        XCTAssertEqual(assertions.began.count, 1, "The refused assertion did not leave a drain running")
        try await waitUntil("home delivered with the second assertion") { reporter.lastReported == .home }
        let states = await api.states
        XCTAssertEqual(states, [.home])
        XCTAssertEqual(assertions.ended, assertions.began)
    }

    func testForegroundCanSendWhenTheFirstAssertionIsRefused() async throws {
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(backgroundTasks: assertions)
        reporter.enterForeground()
        assertions.failNextBegin = true

        reporter.handle(.entered)
        try await waitUntil("foreground home delivered") { reporter.lastReported == .home }
        XCTAssertTrue(assertions.events.isEmpty)
    }

    func testEnteringBackgroundProtectsOrCancelsAnUnprotectedForegroundDrain() async throws {
        for refuseAgain in [false, true] {
            let api = PresenceAPIRecorder()
            await api.hold()
            let assertions = FakeBackgroundTasks()
            let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions)
            reporter.enterForeground()
            assertions.failNextBegin = true
            reporter.handle(.entered)
            try await waitUntil("unprotected foreground request is in flight") { await api.isHeld }

            assertions.failNextBegin = refuseAgain
            reporter.enterBackground()
            XCTAssertEqual(assertions.began.count, refuseAgain ? 0 : 1)
            await api.release()
            if refuseAgain {
                try await waitUntil("unprotected request cancelled on backgrounding") { await api.cancelledCalls == 1 }
                XCTAssertEqual(reporter.unsentState, .home)
                XCTAssertNil(reporter.lastReported)
            } else {
                try await waitUntil("background assertion ran through delivery") { reporter.lastReported == .home }
                XCTAssertNil(reporter.unsentState)
                XCTAssertEqual(assertions.ended, assertions.began)
            }
        }
    }

    func testAssertionExpirationKeepsThePlacePendingForTheNextWake() async throws {
        let location = FakePresenceLocation()
        let api = PresenceAPIRecorder()
        let assertions = FakeBackgroundTasks()
        let scheduler = FakeScheduler()
        let (reporter, _) = try makeReporter(location: location, api: api, scheduler: scheduler, backgroundTasks: assertions)
        await api.hold()
        location.onEvent?(.entered)
        try await waitUntil("held report") { await api.isHeld }

        let expire = try XCTUnwrap(assertions.expire)
        expire()
        expire()
        XCTAssertEqual(assertions.ended, assertions.began)
        XCTAssertEqual(reporter.unsentState, .home)
        XCTAssertEqual(scheduler.pendingReports.last, true)
        await api.release()
        try await waitUntil("old request cancelled") { await api.cancelledCalls == 1 }

        reporter.refresh()
        try await waitUntil("home sent on the next wake") { reporter.lastReported == .home }
        XCTAssertNil(reporter.unsentState)
        XCTAssertEqual(assertions.began.count, 2)
        XCTAssertEqual(assertions.ended, assertions.began)
        XCTAssertEqual(scheduler.pendingReports.last, false)
    }

    func testNewerPlaceInterruptsAnOrdinaryRetryAndReceivesAllItsAttempts() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: Array(repeating: .retryable(delay: nil), count: PresenceReporter.maxReportRetryAttempts + 1))
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions,
                                             sleep: { try await gate.sleep($0) })

        reporter.handle(.exited)
        try await waitUntil("retry wait") { await gate.pending == 1 }
        reporter.handle(.entered)
        XCTAssertEqual(assertions.began.count, 2)
        XCTAssertEqual(assertions.events, [
            .begin(assertions.began[0]), .begin(assertions.began[1]), .end(assertions.began[0]),
        ])

        for retry in 1...PresenceReporter.maxReportRetryAttempts {
            try await waitUntil("home retry \(retry)") {
                let states = await api.states
                let waits = await gate.waits
                return states.count == retry + 1 && waits.count == retry + 1
            }
            XCTAssertEqual(assertions.ended, [assertions.began[0]])
            await gate.releaseAll()
        }
        try await waitUntil("idle") { reporter.lastReported == .home }
        let calls = await api.states
        XCTAssertEqual(calls, [.away, .home, .home, .home])
        let timeouts = await api.timeouts
        XCTAssertEqual(timeouts, [6, 6, 7, 10])
        let waits = await gate.waits
        XCTAssertEqual(waits, [.seconds(1), .seconds(1), .seconds(2)])
        XCTAssertEqual(assertions.ended, assertions.began)
    }

    func testNewerPlaceWaitsForRetryAfter() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 7)])
        let gate = SleepGate()
        let (reporter, _) = try makeReporter(api: api, sleep: { try await gate.sleep($0) })

        reporter.handle(.exited)
        try await waitUntil("server retry pause") { await gate.pending == 1 }
        reporter.handle(.entered)
        try await Task.sleep(for: .milliseconds(30))
        let paused = await api.states
        XCTAssertEqual(paused, [.away])
        let waits = await gate.waits
        XCTAssertEqual(waits.count, 1)
        XCTAssertGreaterThan(waits.first ?? .zero, .seconds(6))

        await gate.releaseAll()
        try await waitUntil("home accepted after the server pause") { reporter.lastReported == .home }
        let calls = await api.states
        XCTAssertEqual(calls, [.away, .home])
    }

    func testLongRetryAfterRemainsInEffectAcrossWakes() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 42)])
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions)
        reporter.handle(.exited)
        try await waitUntil("first drain ended") { assertions.ended.count == 1 }
        reporter.handle(.entered)
        try await waitUntil("second drain ended") { assertions.ended.count == 2 }
        let calls = await api.states
        XCTAssertEqual(calls, [.away])
        XCTAssertEqual(reporter.unsentState, .home)
    }

    func testAssertionEndsOnceAtTheRetryBoundAndThePlaceStaysPending() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: Array(repeating: .retryable(delay: nil), count: PresenceReporter.maxReportRetryAttempts + 1))
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let scheduler = FakeScheduler()
        let (reporter, _) = try makeReporter(api: api, scheduler: scheduler, backgroundTasks: assertions,
                                             sleep: { try await gate.sleep($0) })

        reporter.handle(.exited)
        for expected in 1...PresenceReporter.maxReportRetryAttempts {
            try await waitUntil("wait \(expected)") { await gate.pending == 1 }
            XCTAssertTrue(assertions.ended.isEmpty)
            await gate.releaseAll()
            try await waitUntil("attempt \(expected + 1)") { await api.states.count == expected + 1 }
        }
        try await waitUntil("assertion ended") { assertions.ended.count == 1 }
        assertions.expire?()
        XCTAssertEqual(assertions.ended, assertions.began)
        XCTAssertEqual(reporter.unsentState, .away)
        XCTAssertEqual(scheduler.pendingReports.last, true)
        XCTAssertEqual(scheduler.retryIntervals.last, PresenceReporter.pendingRefreshIntervals[0])
        let waits = await gate.waits
        XCTAssertEqual(waits, [.seconds(1), .seconds(2)])
        let timeouts = await api.timeouts
        XCTAssertEqual(timeouts, HTTPSession.presenceReportTimeouts)
        XCTAssertNil(reporter.lastReported)
    }

    func testDrainUsesGrowingTimeoutsAndChecksBudgetAgainstNextAttemptTimeout() async throws {
        // Attempt 0 fails after 16 s (remaining 11 s -> 1 s + 7 s = 8 s fits);
        // Attempt 1 fails after 1 s (elapsed 18 s, remaining 9 s -> 2 s + 10 s = 12 s exceeds budget,
        // whereas a flat 5 s timeout would wrongly think 2 s + 5 s = 7 s still fits).
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: Array(repeating: .retryable(delay: nil), count: 3))
        await api.setOnCall { index in
            if index == 0 { clock.advance(by: .seconds(16)) }
            else if index == 1 { clock.advance(by: .seconds(1)) }
        }
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions,
                                             sleep: { duration in
                                                 try await gate.sleep(duration)
                                                 clock.advance(by: duration)
                                             },
                                             now: { clock.now })

        reporter.handle(.exited)
        try await waitUntil("first retry wait") { await gate.pending == 1 }
        await gate.releaseAll()
        try await waitUntil("drain stopped before exceeding budget") { assertions.ended.count == 1 }
        let timeouts = await api.timeouts
        XCTAssertEqual(timeouts, [6, 7])
        let waits = await gate.waits
        XCTAssertEqual(waits, [.seconds(1)])
        XCTAssertEqual(reporter.unsentState, .away)

        // Retry-After budget also uses the upcoming attempt's timeout (attempt 1 needs 7 s: 21 + 7 = 28 > 27).
        let retryClock = FakeClock()
        let retryAPI = PresenceAPIRecorder()
        await retryAPI.fail(with: [.retryable(delay: 21)])
        let retryGate = SleepGate()
        let retryAssertions = FakeBackgroundTasks()
        let (retryReporter, _) = try makeReporter(api: retryAPI, backgroundTasks: retryAssertions,
                                                  sleep: { try await retryGate.sleep($0) },
                                                  now: { retryClock.now })

        retryReporter.handle(.exited)
        try await waitUntil("retry-after drain stopped before sleeping") { retryAssertions.ended.count == 1 }
        let retryWaits = await retryGate.waits
        XCTAssertEqual(retryWaits, [])
        let retryStates = await retryAPI.states
        XCTAssertEqual(retryStates, [.away])
    }

    func testLateResumeChecksTheDeadlineAgainBeforeSending() async throws {
        for serverDelay in [nil, 2] as [TimeInterval?] {
            let clock = FakeClock()
            let api = PresenceAPIRecorder()
            await api.fail(with: [.retryable(delay: serverDelay)])
            await api.setOnCall { index in
                if index == 0 { clock.advance(by: .seconds(17)) }
            }
            let gate = SleepGate()
            let assertions = FakeBackgroundTasks()
            let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, sleep: { duration in
                try await gate.sleep(duration)
                clock.advance(by: duration + .seconds(3))
            }, now: { clock.now })

            reporter.handle(.entered)
            try await waitUntil("retry fits when the pause begins") { await gate.pending == 1 }
            await gate.releaseAll()
            try await waitUntil("late resume ends the drain") { assertions.ended == assertions.began }
            let timeouts = await api.timeouts
            XCTAssertEqual(timeouts, [6])
            XCTAssertEqual(reporter.unsentState, .home)
        }
    }

    func testReplacementBearerCannotStartAnAttemptPastTheDeadline() async throws {
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: nil), .retryable(delay: nil)])
        await api.setOnCall { index in clock.advance(by: .seconds([6, 7, 9][min(index, 2)])) }
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, sleep: { duration in
            try await gate.sleep(duration)
            clock.advance(by: duration)
        }, now: { clock.now })
        var target = PresenceFixture.target
        reporter.target = { target }

        reporter.handle(.entered)
        try await waitUntil("first retry pause") { await gate.pending == 1 }
        await gate.releaseAll()
        try await waitUntil("second retry pause") { await gate.pending == 1 }
        await api.hold()
        await gate.releaseAll()
        try await waitUntil("third request in flight") { await api.isHeld }
        target = PresenceReportTarget(origin: target.origin, credential: ReceiptDeviceToken(
            token: "replacement-bearer", tokenID: target.credential.tokenID, expiresAt: target.credential.expiresAt
        ))
        await api.release()

        try await waitUntil("third request finishes at 25 seconds") { assertions.ended == assertions.began }
        let targets = await api.targets
        XCTAssertEqual(targets, Array(repeating: PresenceFixture.target, count: 3))
        XCTAssertEqual(reporter.unsentState, .home)
        XCTAssertNil(reporter.lastReported)
        reporter.deliverPending()
        try await waitUntil("new drain delivers with the replacement") { reporter.lastReported == .home }
        let lastTarget = await api.targets.last
        XCTAssertEqual(lastTarget, target)
    }

    func testForegroundRetriesAfterTheDrainBudget() async throws {
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: nil)])
        await api.setOnCall { index in
            if index == 0 { clock.advance(by: .seconds(20)) }
        }
        try await assertForegroundRetry(api: api, clock: clock, drainPauses: [], retryDelay: .seconds(5), initialCalls: 1)
    }

    func testForegroundRetriesAfterTheAttemptLimit() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: Array(repeating: .retryable(delay: nil), count: 3))
        try await assertForegroundRetry(api: api, clock: FakeClock(), drainPauses: [.seconds(1), .seconds(2)],
                                        retryDelay: .seconds(5), initialCalls: 3)
    }

    func testForegroundRetriesAfterLongRetryAfter() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 300)])
        try await assertForegroundRetry(api: api, clock: FakeClock(), drainPauses: [],
                                        retryDelay: .seconds(300), initialCalls: 1)
    }

    func testTemporarilyMissingTargetKeepsTheForegroundRetryTimer() async throws {
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 300)])
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, sleep: { duration in
            try await gate.sleep(duration)
            clock.advance(by: duration)
        }, now: { clock.now })
        var target: PresenceReportTarget? = PresenceFixture.target
        reporter.target = { target }
        reporter.enterForeground()
        reporter.handle(.entered)
        try await waitUntil("foreground retry is waiting") { await gate.pending == 1 }

        target = nil
        reporter.deliverPending()
        target = PresenceFixture.target
        reporter.deliverPending()
        XCTAssertEqual(assertions.began.count, 1, "The existing timer still owns the retry")

        await gate.releaseAll()
        try await waitUntil("original timer delivers home") { reporter.lastReported == .home }
        let calls = await api.states
        let waits = await gate.waits
        XCTAssertEqual(calls, [.home, .home])
        XCTAssertEqual(waits, [.seconds(300)])
    }

    func testFreshForegroundSampleDoesNotInterruptRetryAfter() async throws {
        let clock = FakeClock()
        let gate = SleepGate()
        let location = FakePresenceLocation()
        let assertions = FakeBackgroundTasks()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 3)])
        let (reporter, _) = try makeReporter(location: location, api: api, backgroundTasks: assertions, sleep: { duration in
            try await gate.sleep(duration)
            clock.advance(by: duration)
        }, now: { clock.now })
        reporter.handle(.entered)
        do {
            try await waitUntil("server retry pause held") { await gate.pending == 1 }
            location.answer = .away
            reporter.enterForeground(refreshLocation: true)
            let before = await api.states
            XCTAssertEqual(before, [.home])
            XCTAssertEqual(reporter.unsentState, .away)
            XCTAssertEqual(assertions.began.count, 2, "Only the new revision extends the preceding drain")
            await gate.releaseAll()
            try await waitUntil("fresh place accepted after Retry-After") { reporter.lastReported == .away }
            let after = await api.states
            let waits = await gate.waits
            XCTAssertEqual(after, [.home, .away])
            XCTAssertEqual(waits, [.seconds(3)])
        } catch {
            reporter.stop(clearingOptIn: true)
            await gate.releaseAll()
            throw error
        }
    }

    private func assertForegroundRetry(api: PresenceAPIRecorder, clock: FakeClock, drainPauses: [Duration],
                                       retryDelay: Duration, initialCalls: Int) async throws {
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, sleep: { duration in
            try await gate.sleep(duration)
            clock.advance(by: duration)
        }, now: { clock.now })
        reporter.enterForeground()
        reporter.handle(.entered)
        for (index, pause) in drainPauses.enumerated() {
            try await waitUntil("drain pause \(index + 1)") {
                let waits = await gate.waits
                return waits.count == index + 1 && waits.last == pause
            }
            await gate.releaseAll()
        }

        try await waitUntil("foreground retry timer") {
            let waits = await gate.waits
            return waits == drainPauses + [retryDelay]
        }
        XCTAssertEqual(assertions.began.count, 1)
        XCTAssertEqual(assertions.ended, assertions.began)
        XCTAssertEqual(reporter.unsentState, .home)
        let before = await api.states
        XCTAssertEqual(before, Array(repeating: .home, count: initialCalls))
        reporter.deliverPending()
        reporter.handle(.determined(.home))
        XCTAssertEqual(assertions.began.count, 1, "Identical places keep the one scheduled retry")

        await gate.releaseAll()
        try await waitUntil("foreground timer delivers home") { reporter.lastReported == .home }
        let after = await api.states
        XCTAssertEqual(after, before + [.home])
        XCTAssertEqual(assertions.began.count, 2)
        XCTAssertEqual(assertions.ended, assertions.began)
    }

    func testStopAndBackgroundingCancelTheForegroundRetryTimer() async throws {
        for stop in [true, false] {
            let clock = FakeClock()
            let api = PresenceAPIRecorder()
            await api.fail(with: [.retryable(delay: 300)])
            let gate = SleepGate()
            let assertions = FakeBackgroundTasks()
            let scheduler = FakeScheduler()
            let (reporter, _) = try makeReporter(api: api, scheduler: scheduler, backgroundTasks: assertions,
                                                 sleep: { try await gate.sleep($0) }, now: { clock.now })
            reporter.enterForeground()
            reporter.handle(.entered)
            try await waitUntil("foreground retry is waiting") { await gate.pending == 1 }

            if stop { reporter.setEnabled(false) } else { reporter.enterBackground() }
            try await waitUntil("foreground timer cancelled") { await gate.pending == 0 }
            clock.advance(by: .seconds(300))
            let calls = await api.states
            let waits = await gate.waits
            XCTAssertEqual(calls, [.home])
            XCTAssertEqual(waits, [.seconds(300)])
            XCTAssertEqual(assertions.ended, assertions.began)
            XCTAssertEqual(reporter.unsentState, stop ? nil : .home)
            if !stop {
                XCTAssertEqual(scheduler.retryIntervals.last, PresenceReporter.pendingRefreshIntervals[0])
                reporter.enterForeground()
                try await waitUntil("pending place delivered after returning to the foreground") {
                    reporter.lastReported == .home
                }
            }
        }
    }

    func testInstallingATokenCancelsTheForegroundRetryTimer() async throws {
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 300)])
        let gate = SleepGate()
        let (reporter, _) = try makeReporter(api: api, sleep: { try await gate.sleep($0) }, now: { clock.now })
        reporter.enterForeground()
        reporter.handle(.entered)
        try await waitUntil("foreground retry is waiting") { await gate.pending == 1 }

        let replacement = PresenceReportTarget(origin: PresenceFixture.origin, credential: fakeDeviceToken)
        reporter.target = { replacement }
        reporter.tokenInstalled(replacement.credential.tokenID, enrolledAgain: false)
        try await waitUntil("install cancelled the old timer") { await gate.pending == 0 }
        XCTAssertEqual(reporter.unsentState, .home)
        reporter.deliverPending()
        try await waitUntil("replacement delivered the pending place") { reporter.lastReported == .home }
        let targets = await api.targets
        XCTAssertEqual(targets, [PresenceFixture.target, replacement])
    }

    func testZeroPastNegativeAndNonFiniteRetryAfterUseNormalBackoff() async throws {
        let invalidDelays: [TimeInterval] = [0, -5, .nan, .infinity, -.infinity]
        for delay in invalidDelays {
            let api = PresenceAPIRecorder()
            await api.fail(with: [.retryable(delay: delay)])
            let gate = SleepGate()
            let (reporter, _) = try makeReporter(api: api, sleep: { try await gate.sleep($0) })

            reporter.handle(.exited)
            try await waitUntil("normal backoff for \(delay)") { await gate.pending == 1 }
            let waits = await gate.waits
            XCTAssertEqual(waits, [.seconds(1)], "delay=\(delay)")
            let before = await api.states
            XCTAssertEqual(before, [.away], "delay=\(delay)")
            await gate.releaseAll()
            try await waitUntil("delivered after normal backoff for \(delay)") { reporter.lastReported == .away }
            let after = await api.states
            XCTAssertEqual(after, [.away, .away], "delay=\(delay)")
        }

        // End-to-end through APIClient + BearerAuthMiddleware for Retry-After: 0 and a past HTTP-date.
        let okJSON = #"{"ok":true,"device_id":"presence-token-id","state":"away","reported_at":1,"effective_armed":false}"#
        for header in ["0", "Thu, 01 Jan 1970 00:00:00 GMT"] {
            let transport = PresenceTransport(replies: [
                .init(status: 429, json: #"{"ok":false}"#, retryAfter: header),
                .init(status: 200, json: okJSON),
            ])
            let gate = SleepGate()
            let (reporter, _) = try makeReporter(api: APIClient(transport: transport),
                                                 sleep: { try await gate.sleep($0) })
            reporter.handle(.exited)
            try await waitUntil("backoff for Retry-After \(header)") { await gate.pending == 1 }
            let waits = await gate.waits
            XCTAssertEqual(waits, [.seconds(1)], header)
            XCTAssertEqual(transport.records.count, 1, header)
            await gate.releaseAll()
            try await waitUntil("delivered for Retry-After \(header)") { reporter.lastReported == .away }
            XCTAssertEqual(transport.records.count, 2, header)
        }
    }

    func testOversizedRetryAfterIsCappedAtThreeHundredSeconds() async throws {
        for huge in [10_000 as TimeInterval, .greatestFiniteMagnitude] {
            let clock = FakeClock()
            let api = PresenceAPIRecorder()
            await api.fail(with: [.retryable(delay: huge)])
            let gate = SleepGate()
            let assertions = FakeBackgroundTasks()
            let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions,
                                                 sleep: { duration in
                                                     try await gate.sleep(duration)
                                                     clock.advance(by: duration)
                                                 },
                                                 now: { clock.now })

            reporter.handle(.exited)
            try await waitUntil("first drain exited") { assertions.ended.count == 1 }

            // At 270 s, 30 s remain -> still too long for a 27 s drain (30 + 6 = 36 > 27).
            clock.advance(by: .seconds(270))
            reporter.deliverPending()
            try await waitUntil("still blocked at 270 s") { assertions.ended.count == 2 }
            let blockedWaits = await gate.waits
            XCTAssertEqual(blockedWaits, [])

            // At 299 s, only 1 s remains because the delay was capped at 300 s (not 10,000 s or overflow).
            clock.advance(by: .seconds(29))
            reporter.deliverPending()
            try await waitUntil("1 s wait left at 299 s") { await gate.pending == 1 }
            let waits = await gate.waits
            XCTAssertEqual(waits, [.seconds(1)])
            await gate.releaseAll()
            try await waitUntil("delivered at 300 s") { reporter.lastReported == .away }
            let states = await api.states
            XCTAssertEqual(states, [.away, .away])
        }
    }

    func testUnretryablePendingPlaceUsesNormalRefreshAndSucceedsBackgroundRefresh() async throws {
        // Missing credential: never schedules the short retry interval, and backgroundRefresh() returns true.
        let noTokenLocation = FakePresenceLocation()
        noTokenLocation.answer = .away
        let noTokenScheduler = FakeScheduler()
        let noTokenAPI = PresenceAPIRecorder()
        let noTokenAssertions = FakeBackgroundTasks()
        let (noToken, _) = try makeReporter(location: noTokenLocation, api: noTokenAPI, scheduler: noTokenScheduler,
                                            backgroundTasks: noTokenAssertions)
        noToken.target = { nil }
        noToken.handle(.exited)
        XCTAssertEqual(noToken.unsentState, .away)
        XCTAssertEqual(noTokenScheduler.retryIntervals.last, .some(nil))
        XCTAssertTrue(noTokenAssertions.began.isEmpty)
        let noTokenSuccess = await noToken.backgroundRefresh()
        XCTAssertTrue(noTokenSuccess)
        XCTAssertTrue(noTokenScheduler.retryIntervals.allSatisfy { $0 == nil })
        let noTokenCalls = await noTokenAPI.states
        XCTAssertEqual(noTokenCalls, [])

        // Refused credential: keeps place pending for foreground, uses normal interval, returns true.
        let refusedLocation = FakePresenceLocation()
        refusedLocation.answer = .home
        let refusedScheduler = FakeScheduler()
        let refusedAPI = PresenceAPIRecorder()
        await refusedAPI.fail(with: [.unauthorized])
        let (refused, _) = try makeReporter(location: refusedLocation, api: refusedAPI, scheduler: refusedScheduler)
        refused.handle(.exited)
        try await waitUntil("refused") { refused.reportingRefused && refused.unsentState == nil }
        refused.handle(.entered)
        XCTAssertEqual(refused.unsentState, .home)
        XCTAssertEqual(refusedScheduler.retryIntervals.last, .some(nil))
        let refusedSuccess = await refused.backgroundRefresh()
        XCTAssertTrue(refusedSuccess)
        XCTAssertEqual(refusedScheduler.retryIntervals.last, .some(nil))

        // Refusal arriving while a newer place is already pending resets the schedule back to the normal interval.
        let raceAPI = PresenceAPIRecorder()
        await raceAPI.hold()
        await raceAPI.fail(with: [.unauthorized])
        let raceScheduler = FakeScheduler()
        let raceAssertions = FakeBackgroundTasks()
        let (raced, _) = try makeReporter(api: raceAPI, scheduler: raceScheduler, backgroundTasks: raceAssertions)
        raced.handle(.exited)
        try await waitUntil("held away") { await raceAPI.isHeld }
        raced.handle(.entered)
        XCTAssertEqual(raceScheduler.retryIntervals.last, PresenceReporter.pendingRefreshIntervals[0])
        await raceAPI.release()
        try await waitUntil("refused drain ended") { raceAssertions.ended == raceAssertions.began && raced.reportingRefused }
        XCTAssertEqual(raced.unsentState, .home)
        XCTAssertEqual(raceScheduler.retryIntervals.last, .some(nil))
    }

    func testPendingRefreshIntervalLengthensAcrossFailedWakesAndResets() async throws {
        let location = FakePresenceLocation()
        location.answer = .away
        let api = PresenceAPIRecorder()
        let attemptsPerWake = PresenceReporter.maxReportRetryAttempts + 1
        await api.fail(with: Array(repeating: .retryable(delay: nil), count: attemptsPerWake * 8))
        let scheduler = FakeScheduler()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(location: location, api: api, scheduler: scheduler,
                                             backgroundTasks: assertions,
                                             sleep: { _ in try await Task.sleep(for: .milliseconds(5)) })

        reporter.handle(.exited)
        try await waitUntil("initial crossing failed") { assertions.ended.count == 1 }
        XCTAssertEqual(scheduler.retryIntervals.last, 5 * 60)

        for expected in [15 * 60, 30 * 60, 60 * 60, 60 * 60] as [TimeInterval] {
            let before = await api.states.count
            let ok = await reporter.backgroundRefresh()
            XCTAssertFalse(ok)
            let after = await api.states.count
            XCTAssertEqual(after, before + attemptsPerWake)
            XCTAssertEqual(scheduler.retryIntervals.last, expected)
        }

        // A new place resets the retry interval back to 5 min.
        location.answer = .home
        let endedBeforeHome = assertions.ended.count
        reporter.handle(.entered)
        try await waitUntil("new place failed") { assertions.ended.count == endedBeforeHome + 1 }
        XCTAssertEqual(scheduler.retryIntervals.last, 5 * 60)

        let okHomeFail = await reporter.backgroundRefresh()
        XCTAssertFalse(okHomeFail)
        XCTAssertEqual(scheduler.retryIntervals.last, 15 * 60)

        // A delivered report resets back to the normal interval and clears the backoff for future failures.
        await api.fail(with: [])
        let okDelivered = await reporter.backgroundRefresh()
        XCTAssertTrue(okDelivered)
        XCTAssertEqual(reporter.lastReported, .home)
        XCTAssertEqual(scheduler.retryIntervals.last, .some(nil))

        await api.fail(with: Array(repeating: .retryable(delay: nil), count: attemptsPerWake))
        let endedBeforeRetry = assertions.ended.count
        reporter.handle(.exited)
        try await waitUntil("later failure starts at 5 min") { assertions.ended.count == endedBeforeRetry + 1 }
        XCTAssertEqual(scheduler.retryIntervals.last, 5 * 60)
    }

    func testLateLocationAnswerDoesNotRestartTheSamePlaceInABackgroundRefresh() async throws {
        try await assertLateLocationAnswer(.away, firstDrainSucceeds: false, expected: [.away, .away, .away])
        try await assertLateLocationAnswer(.away, firstDrainSucceeds: true, expected: [.away])
        try await assertLateLocationAnswer(.home, firstDrainSucceeds: false, expected: [.away, .away, .away, .home])
    }

    func testASampleAfterAPauseCountsAsNewDuringABackgroundRefresh() async throws {
        let api = PresenceAPIRecorder()
        await api.hold()
        let polls = SleepGate()
        let (reporter, _) = try makeReporter(api: api, sleep: { try await polls.sleep($0) })
        reporter.handle(.exited)
        try await waitUntil("the report is in flight") { await api.isHeld }
        let wake = Task { await reporter.backgroundRefresh() }
        defer {
            wake.cancel()
            Task {
                await api.release()
                await polls.releaseAll()
            }
        }
        try await waitUntil("the refresh waits") { await polls.pending == 1 }

        reporter.pauseReporting()
        XCTAssertNil(reporter.unsentState)
        await api.release()
        reporter.resumeReporting()
        reporter.handle(.determined(.away))
        try await waitUntil("the same place is sent again") { await api.states == [.away, .away] }
        try await waitUntil("it was delivered") { reporter.lastReported == .away }
        await polls.releaseAll()
        wake.cancel()
        _ = await wake.value
    }

    func testPauseEndsAnInFlightStateRequestAndIgnoresCrossings() throws {
        let assertions = FakeBackgroundTasks()
        assertions.isInBackground = true
        let location = FakePresenceLocation()
        let (reporter, _) = try makeReporter(location: location, backgroundTasks: assertions)
        reporter.refresh()
        XCTAssertEqual(location.stateRequests, 1)
        XCTAssertEqual(assertions.began.count, 1)
        XCTAssertTrue(assertions.ended.isEmpty)

        reporter.pauseReporting()
        XCTAssertEqual(assertions.ended, assertions.began, "Pause must end any in-flight state assertion")

        reporter.handle(.exited)
        XCTAssertNil(reporter.unsentState, "Crossings during a pause must not be recorded")
        reporter.handle(.entered)
        XCTAssertNil(reporter.unsentState)
    }

    private func assertLateLocationAnswer(_ answer: ReportedPresence, firstDrainSucceeds: Bool,
                                          expected: [ReportedPresence]) async throws {
        let location = FakePresenceLocation()
        let api = PresenceAPIRecorder()
        if !firstDrainSucceeds {
            await api.fail(with: Array(repeating: .retryable(delay: 0.5), count: 3))
        }
        let clock = FakeClock()
        let assertions = FakeBackgroundTasks()
        let polls = SleepGate()
        let (reporter, _) = try makeReporter(location: location, api: api, backgroundTasks: assertions, sleep: { duration in
            if duration == .seconds(1) {
                try await polls.holdFirst(duration)
            } else {
                clock.advance(by: duration)
            }
        }, now: { clock.now })

        reporter.target = { nil }
        reporter.handle(.exited)
        reporter.target = { PresenceFixture.target }
        let wake = Task { await reporter.backgroundRefresh() }
        try await waitUntil("refresh is waiting on the late location answer") { await polls.pending == 1 }
        try await waitUntil("first drain has ended") { assertions.ended.count == 1 }
        clock.advance(by: .seconds(1))

        reporter.deliverPending()
        XCTAssertEqual(assertions.began.count, 1, "A second delivery in the same refresh cannot retry the same revision")
        location.onEvent?(.determined(answer))
        let secondDrainExpected = answer == .home
        XCTAssertEqual(assertions.began.count, secondDrainExpected ? 2 : 1)
        if secondDrainExpected {
            try await waitUntil("the new place was delivered") { reporter.lastReported == .home }
        }
        await polls.releaseAll()
        let result = await wake.value
        XCTAssertEqual(result, firstDrainSucceeds || secondDrainExpected)
        let calls = await api.states
        XCTAssertEqual(calls, expected)
        XCTAssertEqual(reporter.unsentState, result ? nil : .away)
    }

    func testBackgroundRefreshReturnsFalseWhileAwaitingStateOrMonitoringRetry() async throws {
        // Still awaiting CoreLocation state when the poll bound expires.
        let silentLocation = FakePresenceLocation()
        let (silent, _) = try makeReporter(location: silentLocation)
        let silentResult = await silent.backgroundRefresh()
        XCTAssertFalse(silentResult)

        // Monitoring failed twice so a delayed registration retry is pending when the poll bound expires.
        let failingLocation = FakePresenceLocation()
        let pollGate = SleepGate()
        let retryGate = SleepGate()
        let (retrying, _) = try makeReporter(location: failingLocation, sleep: { duration in
            if duration == .seconds(1) {
                try await pollGate.holdFirst(duration)
            } else {
                try await retryGate.sleep(duration)
            }
        })
        let wake = Task { await retrying.backgroundRefresh() }
        try await waitUntil("refresh poll held") { await pollGate.pending == 1 }
        failingLocation.failMonitoring()
        failingLocation.failMonitoring()
        try await waitUntil("monitoring retry held") { await retryGate.pending == 1 }
        await pollGate.releaseAll()
        let retryResult = await wake.value
        XCTAssertFalse(retryResult)
        await retryGate.releaseAll()
        try await waitUntil("monitoring retry completed") { failingLocation.stateRequests >= 3 }
    }

    func testRetryAfterIsClearedByStopWithdrawalAndInstallingAnotherToken() async throws {
        // 1. stop(clearingOptIn: true) and stop(clearingOptIn: false) clear retryAfter.
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 42)])
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, now: { clock.now })
        reporter.handle(.exited)
        try await waitUntil("rate-limited drain ended") { assertions.ended.count == 1 }

        reporter.stop(clearingOptIn: true)
        reporter.setEnabled(true)
        _ = await reporter.setHomeHere()
        reporter.handle(.entered)
        try await waitUntil("delivered immediately after opt-out stop") { reporter.lastReported == .home }

        await api.fail(with: [.retryable(delay: 42)])
        let endedBeforeUnpair = assertions.ended.count
        reporter.handle(.exited)
        try await waitUntil("second rate-limited drain ended") { assertions.ended.count == endedBeforeUnpair + 1 }
        reporter.stop(clearingOptIn: false)
        reporter.settleUnpaired()
        reporter.handle(.entered)
        try await waitUntil("delivered immediately after unpair stop") { await api.states.count == 4 }

        // 2. recordWithdrawal clears retryAfter.
        let withdrawAPI = PresenceAPIRecorder()
        await withdrawAPI.fail(with: [.retryable(delay: 42)])
        let withdrawAssertions = FakeBackgroundTasks()
        let (withdrawn, _) = try makeReporter(api: withdrawAPI, backgroundTasks: withdrawAssertions, now: { clock.now })
        withdrawn.handle(.exited)
        try await waitUntil("withdrawn rate-limited drain ended") { withdrawAssertions.ended.count == 1 }
        withdrawn.recordWithdrawal(of: PresenceFixture.credential.tokenID,
                                   for: PresenceBinding(origin: PresenceFixture.origin, actor: "owner"))
        withdrawn.handle(.entered)
        try await waitUntil("delivered immediately after withdrawal") { withdrawn.lastReported == .home }

        // 3. tokenInstalled clears both a dormant retryAfter and an active retryAfter wait.
        let installAPI = PresenceAPIRecorder()
        await installAPI.fail(with: [.retryable(delay: 42)])
        let installAssertions = FakeBackgroundTasks()
        var currentTarget = PresenceFixture.target
        let (installed, _) = try makeReporter(api: installAPI, backgroundTasks: installAssertions, now: { clock.now })
        installed.target = { currentTarget }
        installed.handle(.exited)
        try await waitUntil("install rate-limited drain ended") { installAssertions.ended.count == 1 }
        let replacement = PresenceReportTarget(
            origin: PresenceFixture.origin,
            credential: ReceiptDeviceToken(token: "repaired-token", tokenID: "repaired-id", expiresAt: .string("e"))
        )
        currentTarget = replacement
        installed.tokenInstalled("repaired-id", enrolledAgain: true)
        installed.deliverPending()
        try await waitUntil("delivered immediately after tokenInstalled") { installed.lastReported == .away }
        let installTargets = await installAPI.targets
        XCTAssertEqual(installTargets, [PresenceFixture.target, replacement])

        let activeAPI = PresenceAPIRecorder()
        await activeAPI.fail(with: [.retryable(delay: 7)])
        let activeGate = SleepGate()
        var activeTarget = PresenceFixture.target
        let (active, _) = try makeReporter(api: activeAPI, sleep: { try await activeGate.sleep($0) }, now: { clock.now })
        active.target = { activeTarget }
        active.handle(.exited)
        try await waitUntil("waiting on active retryAfter") { await activeGate.pending == 1 }
        let secondReplacement = PresenceReportTarget(
            origin: PresenceFixture.origin,
            credential: ReceiptDeviceToken(token: "repaired-token-2", tokenID: "repaired-id-2", expiresAt: .string("e"))
        )
        activeTarget = secondReplacement
        active.tokenInstalled("repaired-id-2", enrolledAgain: true)
        try await waitUntil("active retryAfter interrupted by new token") { active.lastReported == .away }
        let activeTargets = await activeAPI.targets
        XCTAssertEqual(activeTargets, [PresenceFixture.target, secondReplacement])
    }

    func testRetryAfterIsDiscardedWhenTheUsableBearerChangesWithoutAnInstallNotification() async throws {
        for delay in [7, 300] as [TimeInterval] {
            let api = PresenceAPIRecorder()
            await api.fail(with: [.retryable(delay: delay)])
            let gate = SleepGate()
            let clock = FakeClock()
            let assertions = FakeBackgroundTasks()
            let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, sleep: { duration in
                try await gate.sleep(duration)
                clock.advance(by: duration)
            }, now: { clock.now })
            var target = PresenceFixture.target
            reporter.target = { target }

            reporter.handle(.entered)
            if delay == 7 {
                try await waitUntil("short server pause") { await gate.pending == 1 }
            } else {
                try await waitUntil("long server pause ended the drain") { assertions.ended.count == 1 }
            }

            target = PresenceReportTarget(origin: target.origin, credential: ReceiptDeviceToken(
                token: "same-slot-replacement", tokenID: target.credential.tokenID, expiresAt: target.credential.expiresAt
            ))
            reporter.deliverPending()
            try await waitUntil("new bearer delivers without waiting for the old server pause") {
                reporter.lastReported == .home
            }
            let calls = await api.targets
            XCTAssertEqual(calls, [PresenceFixture.target, target])
            XCTAssertEqual(assertions.ended, assertions.began)
        }
    }

    func testTemporarilyMissingTargetKeepsRetryAfterAcrossDrains() async throws {
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.fail(with: [.retryable(delay: 300)])
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions, now: { clock.now })
        var target: PresenceReportTarget? = PresenceFixture.target
        reporter.target = { target }
        reporter.handle(.exited)
        try await waitUntil("initial drain ended with a long server pause") { assertions.ended.count == 1 }

        target = nil
        reporter.deliverPending()
        target = PresenceFixture.target
        reporter.deliverPending()
        try await waitUntil("next drain ended before the server pause expired") { assertions.ended.count == 2 }
        let paused = await api.states
        XCTAssertEqual(paused, [.away])
        XCTAssertEqual(reporter.unsentState, .away)

        clock.advance(by: .seconds(300))
        reporter.deliverPending()
        try await waitUntil("pending place delivered after Retry-After") { reporter.lastReported == .away }
        let calls = await api.states
        XCTAssertEqual(calls, [.away, .away])
    }

    func testSupersedingPlaceGivesRunningDrainAFreshDeadlineAndHandsOffAssertion() async throws {
        let clock = FakeClock()
        let api = PresenceAPIRecorder()
        await api.hold()
        await api.fail(with: [.retryable(delay: nil), .retryable(delay: nil), .retryable(delay: nil)])
        await api.setOnCall { index in
            if index == 1 { clock.advance(by: .seconds(6)) }
            else if index == 2 { clock.advance(by: .seconds(7)) }
        }
        let gate = SleepGate()
        let assertions = FakeBackgroundTasks()
        let (reporter, _) = try makeReporter(api: api, backgroundTasks: assertions,
                                             sleep: { duration in
                                                 try await gate.sleep(duration)
                                                 clock.advance(by: duration)
                                             },
                                             now: { clock.now })

        reporter.handle(.exited)
        try await waitUntil("held away") { await api.isHeld }
        XCTAssertEqual(assertions.events, [.begin(assertions.began[0])])
        let staleExpire = try XCTUnwrap(assertions.handlers[assertions.began[0]])

        // 20 s elapsed on the old drain (only 7 s left); superseding gives a fresh 27 s deadline (to t = 47 s).
        clock.advance(by: .seconds(20))
        reporter.handle(.entered)
        XCTAssertEqual(assertions.began.count, 2)
        XCTAssertEqual(assertions.events, [
            .begin(assertions.began[0]), .begin(assertions.began[1]), .end(assertions.began[0]),
        ])
        // The old assertion's late expiration handler must not cancel the drain or end anything again.
        staleExpire()
        XCTAssertEqual(assertions.events, [
            .begin(assertions.began[0]), .begin(assertions.began[1]), .end(assertions.began[0]),
        ])

        await api.release()
        for expected in 1...PresenceReporter.maxReportRetryAttempts {
            try await waitUntil("home retry \(expected)") {
                let pending = await gate.pending
                let waitCount = await gate.waits.count
                return pending == 1 && waitCount == expected
            }
            XCTAssertEqual(assertions.ended, [assertions.began[0]])
            await gate.releaseAll()
        }
        try await waitUntil("home delivered on fresh deadline") { reporter.lastReported == .home }
        try await waitUntil("handoff assertion ended") { assertions.ended == assertions.began }
        XCTAssertEqual(assertions.events, [
            .begin(assertions.began[0]), .begin(assertions.began[1]),
            .end(assertions.began[0]), .end(assertions.began[1]),
        ])
        let timeouts = await api.timeouts
        XCTAssertEqual(timeouts, [6, 6, 7, 10])
        assertions.handlers[assertions.began[1]]?()
        XCTAssertEqual(assertions.ended, assertions.began)

        // If the replacement assertion is refused (.invalid), the existing assertion stays alive and ends once.
        let fallbackAPI = PresenceAPIRecorder()
        await fallbackAPI.hold()
        let fallbackAssertions = FakeBackgroundTasks()
        let (fallback, _) = try makeReporter(api: fallbackAPI, backgroundTasks: fallbackAssertions)
        fallback.handle(.exited)
        try await waitUntil("held fallback away") { await fallbackAPI.isHeld }
        fallbackAssertions.failNextBegin = true
        fallback.handle(.entered)
        XCTAssertEqual(fallbackAssertions.began.count, 1)
        XCTAssertTrue(fallbackAssertions.ended.isEmpty)
        await fallbackAPI.release()
        try await waitUntil("fallback home delivered") { fallback.lastReported == .home }
        try await waitUntil("fallback assertion ended") { fallbackAssertions.ended == fallbackAssertions.began }

        // Expiring the handed-off assertion cancels the drain, keeps the newer place pending, and ends once.
        let expiringAPI = PresenceAPIRecorder()
        await expiringAPI.hold()
        let expiringAssertions = FakeBackgroundTasks()
        let (expiring, _) = try makeReporter(api: expiringAPI, backgroundTasks: expiringAssertions)
        expiring.handle(.exited)
        try await waitUntil("held expiring away") { await expiringAPI.isHeld }
        expiring.handle(.entered)
        XCTAssertEqual(expiringAssertions.began.count, 2)
        let secondExpire = try XCTUnwrap(expiringAssertions.handlers[expiringAssertions.began[1]])
        secondExpire()
        secondExpire()
        XCTAssertEqual(expiringAssertions.ended, expiringAssertions.began)
        XCTAssertEqual(expiring.unsentState, .home)
        await expiringAPI.release()
        try await waitUntil("expiring request cancelled") { await expiringAPI.cancelledCalls == 1 }
    }

    func testTokenReplacedWhileASuccessfulReportIsInFlightSendsAgainWithTheNewToken() async throws {
        let api = PresenceAPIRecorder()
        await api.hold()
        let rotated = PresenceReportTarget(
            origin: PresenceFixture.origin,
            credential: ReceiptDeviceToken(token: "rotated-token", tokenID: "rotated-token-id", expiresAt: .string("e"))
        )
        var currentTarget = PresenceFixture.target
        let (reporter, _) = try makeReporter(api: api)
        reporter.target = { currentTarget }

        reporter.handle(.exited)
        try await waitUntil("away held on old token") { await api.isHeld }
        currentTarget = rotated
        await api.hold()
        await api.release()

        try await waitUntil("second send held on new token") {
            let count = await api.calls.count
            let held = await api.isHeld
            return count == 2 && held
        }
        XCTAssertNil(reporter.lastReported, "A success for the replaced token does not settle the pending state")
        XCTAssertEqual(reporter.unsentState, .away)

        await api.release()
        try await waitUntil("delivered on new token") { reporter.lastReported == .away && reporter.unsentState == nil }
        let targets = await api.targets
        XCTAssertEqual(targets, [PresenceFixture.target, rotated])
        let states = await api.states
        XCTAssertEqual(states, [.away, .away])
    }

    func testDisableDuringAnInFlightSendStopsMonitoringDeletesHomeAndSendsNothingMore() async throws {
        let location = FakePresenceLocation()
        let api = PresenceAPIRecorder()
        let scheduler = FakeScheduler()
        let assertions = FakeBackgroundTasks()
        await api.hold()
        let (reporter, store) = try makeReporter(location: location, api: api, scheduler: scheduler, backgroundTasks: assertions)

        reporter.handle(.exited)
        try await waitUntil("held send") { await api.isHeld }
        reporter.setEnabled(false)
        XCTAssertEqual(assertions.began.count, 1)
        XCTAssertEqual(assertions.ended, assertions.began)
        assertions.expire?()
        XCTAssertEqual(assertions.ended, assertions.began)
        reporter.handle(.entered)
        await api.release()
        reporter.refresh()

        XCTAssertFalse(reporter.isEnabled)
        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(reporter.hasHome)
        XCTAssertNil(store.loadHome())
        XCTAssertNil(location.monitored)
        XCTAssertEqual(scheduler.cancelled, 1)
        try await waitUntil("held send returned") { !(await api.isHeld) }
        XCTAssertNil(reporter.lastReported, "A response for a stopped reporter changes nothing")
        let calls = await api.states
        XCTAssertEqual(calls, [.away])
    }

    func testUnauthorizedStopsReportingAndAsksForANewPairing() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: [.unauthorized])
        let (reporter, _) = try makeReporter(api: api)

        reporter.handle(.exited)
        try await waitUntil("refused") { reporter.reportingRefused }
        let calls = await api.states
        XCTAssertEqual(calls, [.away])

        // The same bearer is not sent again in the background.
        reporter.handle(.entered)
        reporter.refresh()
        await reporter.backgroundRefresh()
        try await Task.sleep(for: .milliseconds(50))
        let blocked = await api.states
        XCTAssertEqual(blocked, [.away])
        XCTAssertEqual(reporter.unsentState, .home, "The newest place waits")

        // Foreground: one more try, refused again.
        await api.fail(with: [.unauthorized])
        reporter.allowRefusedRetry()
        XCTAssertTrue(reporter.reportingRefused)
        reporter.deliverPending()
        try await waitUntil("refused again") { reporter.unsentState == nil }
        reporter.handle(.exited)
        try await Task.sleep(for: .milliseconds(50))
        let retried = await api.states
        XCTAssertEqual(retried, [.away, .home])

        // Another credential reports at once.
        let replacement = PresenceReportTarget(
            origin: PresenceFixture.origin,
            credential: ReceiptDeviceToken(token: "rotated-token", tokenID: "presence-token-id", expiresAt: .string("e"))
        )
        reporter.target = { replacement }
        reporter.deliverPending()
        try await waitUntil("accepted") { reporter.lastReported == .away }
        XCTAssertFalse(reporter.reportingRefused)
    }

    func testAnExpiredTokenAsksForAnotherOnlyInTheForeground() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: [.expired])
        let (reporter, _) = try makeReporter(api: api)
        var expired: [PresenceReportTarget] = []
        reporter.onExpired = { expired.append($0) }

        reporter.handle(.exited)
        try await waitUntil("refused in the background") { reporter.reportingRefused }
        XCTAssertNil(reporter.unsentState)
        XCTAssertEqual(expired, [])

        await api.fail(with: [.expired])
        reporter.enterForeground()
        reporter.handle(.entered)
        try await waitUntil("refused in the foreground") { !expired.isEmpty }
        XCTAssertEqual(expired, [PresenceFixture.target])
        XCTAssertFalse(reporter.isRemoved, "A token that ends removes nobody from the alarm")
    }

    func testARefusalOfAnEarlierTokenSaysNothingAboutTheNewOne() async throws {
        let replacement = PresenceReportTarget(origin: PresenceFixture.origin, credential: ReceiptDeviceToken(
            token: "replacement", tokenID: "replacement-id", expiresAt: .string("test-expiry")
        ))
        for failure in [PresenceReportFailure.forbidden, .expired] {
            let api = PresenceAPIRecorder()
            await api.fail(with: [failure])
            await api.hold()
            let (reporter, _) = try makeReporter(api: api)
            reporter.onExpired = { _ in XCTFail("The new token hasn't ended") }
            reporter.enterForeground()
            reporter.handle(.exited)
            try await waitUntil("in flight") { await api.isHeld }
            reporter.target = { replacement }
            await api.release()
            try await waitUntil("sent with the new token") { reporter.lastReported == .away }
            XCTAssertFalse(reporter.isRemoved, "\(failure)")
        }
    }

    func testARemovalIsRememberedUntilThisIPhoneIsEnrolledAgain() async throws {
        let api = PresenceAPIRecorder()
        await api.fail(with: [.forbidden])
        let (reporter, store) = try makeReporter(api: api)
        reporter.onExpired = { _ in XCTFail("The token is still good") }
        reporter.enterForeground()
        reporter.handle(.exited)
        try await waitUntil("refused") { reporter.reportingRefused }
        XCTAssertTrue(reporter.isRemoved)
        let relaunched = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        XCTAssertTrue(relaunched.isRemoved)

        reporter.tokenInstalled("a-token-without-presence", enrolledAgain: false)
        XCTAssertTrue(reporter.isRemoved)
        reporter.tokenInstalled("an-enrolled-token", enrolledAgain: true)
        XCTAssertFalse(reporter.isRemoved)
        XCTAssertNil(store.record.isRemoved)

        // An older hestia refuses the route itself. A report that is accepted later shows that nobody was removed.
        await api.fail(with: [.forbidden])
        reporter.handle(.entered)
        try await waitUntil("refused again") { reporter.reportingRefused }
        XCTAssertTrue(reporter.isRemoved)
        reporter.allowRefusedRetry()
        reporter.handle(.exited)
        try await waitUntil("accepted") { reporter.lastReported == .away }
        XCTAssertFalse(reporter.isRemoved)
    }

    func testARemovalStoredByVersion222OutlivesEveryReplacedToken() throws {
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        store.account = "test-account"
        store.saveWithdrawal(PresenceWithdrawal(account: "test-account", deviceID: "removed-token"))
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        XCTAssertTrue(reporter.isRemoved)

        for token in ["first-replacement", "second-replacement"] {
            reporter.tokenInstalled(token, enrolledAgain: false)
            XCTAssertTrue(reporter.isRemoved, token)
        }
        XCTAssertNil(store.loadWithdrawal())
        XCTAssertTrue(PresenceReporter(api: nil, location: FakePresenceLocation(), store: store).isRemoved)
        reporter.tokenInstalled("an-enrolled-token", enrolledAgain: true)
        XCTAssertFalse(reporter.isRemoved)
    }

    func testRejectedReportsAreDroppedWithoutRetrying() async throws {
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(api: api)
        await api.fail(with: [.rejected, .rejected])
        reporter.handle(.entered)
        try await waitUntil("the first rejection") { await api.states.count == 1 }
        reporter.handle(.exited)
        try await waitUntil("the second rejection") { await api.states.count == 2 }
        XCTAssertFalse(reporter.reportingRefused)
        XCTAssertNil(reporter.lastReported)
    }

    func testAnUnsentAwayIsNeverReplayedAfterARelaunch() async throws {
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(PresenceFixture.home)
        let firstAPI = PresenceAPIRecorder()
        let first = PresenceReporter(api: firstAPI, location: FakePresenceLocation(), store: store)
        first.isAllowed = { true }
        first.handle(.exited)
        XCTAssertEqual(first.unsentState, .away)

        // A new process with a usable credential: nothing is sent until iOS gives the current state.
        let api = PresenceAPIRecorder()
        let location = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let second = PresenceReporter(api: api, location: location, store: store, backgroundTasks: FakeBackgroundTasks())
        XCTAssertEqual(location.startCount, 0, "The region iOS already monitors is not registered again")
        second.isAllowed = { true }
        second.target = { PresenceFixture.target }
        XCTAssertNil(second.unsentState)
        second.deliverPending()
        second.refresh()
        for _ in 0..<20 { await Task.yield() }
        let none = await api.states
        XCTAssertEqual(none, [])

        location.answer = .home
        second.refresh()
        try await waitUntil("the current state") { second.lastReported == .home }
        let calls = await api.states
        XCTAssertEqual(calls, [.home], "The obsolete away never reaches hestia")
        let firstCalls = await firstAPI.states
        XCTAssertEqual(firstCalls, [])
    }

    func testRegionIsRegisteredOnlyWhenHomeOrMonitoringChanges() async throws {
        let location = FakePresenceLocation()
        let (reporter, _) = try makeReporter(location: location)
        XCTAssertEqual(location.startCount, 1)
        reporter.handle(.authorizationChanged(.always))
        reporter.handle(.authorizationChanged(.always))
        reporter.refresh()
        XCTAssertEqual(location.startCount, 1)

        location.fix = .success(HomeLocation(latitude: 11, longitude: 21))
        await reporter.setHomeHere()
        XCTAssertEqual(location.startCount, 2)
        XCTAssertEqual(location.monitored?.home, HomeLocation(latitude: 11, longitude: 21))
    }

    func testProvisionalAlwaysDowngradeShowsTheNoticeWithoutPromptingAgain() throws {
        let location = FakePresenceLocation(authorization: .whenInUse)
        let (reporter, _) = try makeReporter(enabled: false, home: nil, location: location)
        reporter.setEnabled(true)
        XCTAssertEqual(location.alwaysRequests, 1)
        reporter.handle(.authorizationChanged(.always))
        XCTAssertNil(reporter.notice)
        // iOS later turns a provisional Always back into While Using.
        reporter.handle(.authorizationChanged(.whenInUse))
        XCTAssertEqual(reporter.notice, .needsAlways)
        XCTAssertEqual(location.alwaysRequests, 1)
        XCTAssertFalse(reporter.isMonitoringReady)
    }

    func testAStaleFailureForAnOldBearerNeverDiscardsANewerPlace() async throws {
        let api = PresenceAPIRecorder()
        await api.hold()
        await api.fail(with: [.unauthorized])
        let (reporter, store) = try makeReporter(api: api)
        let rotated = PresenceReportTarget(
            origin: PresenceFixture.origin,
            credential: ReceiptDeviceToken(token: "rotated-token", tokenID: "presence-token-id", expiresAt: .string("e"))
        )
        var target = PresenceFixture.target
        reporter.target = { target }

        reporter.handle(.exited)
        try await waitUntil("away held on the old bearer") { await api.isHeld }
        target = rotated
        reporter.handle(.entered)
        await api.release()

        try await waitUntil("home sent with the new bearer") { await api.states == [.away, .home] }
        try await waitUntil("accepted") { reporter.lastReported == .home }
        XCTAssertFalse(reporter.reportingRefused, "A late 401 for the old bearer asks for nothing")
        XCTAssertNil(reporter.unsentState)
        let targets = await api.targets
        XCTAssertEqual(targets, [PresenceFixture.target, rotated])
    }

    func testANewHomeDropsAPlaceRecordedForThePreviousHome() async throws {
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(api: api)
        reporter.target = { nil }
        reporter.handle(.exited)
        XCTAssertEqual(reporter.unsentState, .away)
        await reporter.setHomeHere()
        XCTAssertNil(reporter.unsentState)
        reporter.target = { PresenceFixture.target }
        reporter.deliverPending()
        let calls = await api.states
        XCTAssertEqual(calls, [])
    }

    func testIntentAndHomeAreBoundToOneAccount() throws {
        let (reporter, store) = try makeReporter()
        reporter.bind(nil)
        XCTAssertNil(store.account)
        reporter.bind(PresenceBinding(origin: PresenceFixture.origin, actor: "owner"))
        let bound = store.account
        XCTAssertNotNil(bound)
        XCTAssertFalse(bound?.contains("owner") ?? true, "Only a digest is stored")
        reporter.bind(PresenceBinding(origin: PresenceFixture.origin, actor: "owner"))
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertEqual(reporter.binding, PresenceBinding(origin: PresenceFixture.origin, actor: "owner"))

        reporter.bind(PresenceBinding(origin: PresenceFixture.origin, actor: "second"))
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertFalse(store.isEnabled)
        XCTAssertNil(store.loadHome())
        XCTAssertNotEqual(store.account, bound)
        XCTAssertNil(store.binding, "The binding is stored only with an active opt-in")
        XCTAssertNil(reporter.binding, "Not opted in: no binding is offered for a report")
    }

    func testAWakeRecordedWithoutACredentialSendsOnlyTheNewestStateOnRefresh() async throws {
        let location = FakePresenceLocation()
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(location: location, api: api)
        var target: PresenceReportTarget?
        reporter.target = { target }

        reporter.handle(.exited)
        reporter.handle(.entered)
        reporter.handle(.exited)
        try await waitUntil("drain gave up without a credential") { location.stateRequests == 0 }
        await Task.yield()
        let none = await api.states
        XCTAssertEqual(none, [])

        target = PresenceFixture.target
        reporter.refresh()
        try await waitUntil("newest delivered") { await api.states == [.away] }
        try await waitUntil("idle") { reporter.lastReported == .away }
    }

    func testNoCredentialKeepsTheNewestStatePendingWithoutSending() async throws {
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(api: api)
        var target: PresenceReportTarget?
        reporter.target = { target }

        reporter.handle(.exited)
        reporter.handle(.entered)
        target = PresenceFixture.target
        reporter.handle(.entered)
        try await waitUntil("sent once the credential exists") { await api.states == [.home] }

        reporter.isAllowed = { false }
        reporter.handle(.exited)
        let calls = await api.states
        XCTAssertEqual(calls, [.home])
    }

    func testOptInAsksForWhileUsingThenAlwaysAndSetsHomeOnTheDevice() async throws {
        let location = FakePresenceLocation(authorization: .notDetermined)
        location.answer = .home
        let api = PresenceAPIRecorder()
        let (reporter, store) = try makeReporter(enabled: false, home: nil, location: location, api: api)

        reporter.setEnabled(true)
        XCTAssertTrue(store.isEnabled)
        XCTAssertEqual(location.whenInUseRequests, 1)
        await reporter.setHomeHere()
        XCTAssertEqual(location.whenInUseRequests, 2, "Set home asks for permission first")
        XCTAssertFalse(reporter.hasHome)

        reporter.handle(.authorizationChanged(.whenInUse))
        XCTAssertEqual(location.alwaysRequests, 1)
        XCTAssertEqual(reporter.notice, .needsAlways)
        reporter.handle(.authorizationChanged(.whenInUse))
        XCTAssertEqual(location.alwaysRequests, 1, "Always is requested once")

        await reporter.setHomeHere()
        XCTAssertEqual(store.loadHome(), PresenceFixture.home)
        XCTAssertTrue(reporter.hasHome)
        XCTAssertNil(location.monitored, "Region wakes need Always")

        reporter.handle(.authorizationChanged(.always))
        XCTAssertNil(reporter.notice)
        XCTAssertEqual(location.monitored?.radius, AlarmPresenceContract.homeRadius)
        try await waitUntil("initial state") { await api.states == [.home] }

        reporter.setEnabled(true)
        XCTAssertEqual(location.whenInUseRequests, 2, "Enabling twice changes nothing")
    }

    func testAFailedHomeRegionIsRegisteredAgain() async throws {
        let location = FakePresenceLocation()
        let gate = SleepGate()
        let (reporter, _) = try makeReporter(location: location, sleep: { try await gate.sleep($0) })
        let starts = location.startCount
        location.answer = .home

        location.answer = nil
        location.failMonitoring()
        XCTAssertEqual(reporter.notice, .monitoringFailed)
        XCTAssertEqual(location.startCount, starts + 1, "The first retry is immediate, within a background wake")

        location.failMonitoring()
        try await waitUntil("waiting") { await gate.pending == 1 }
        XCTAssertEqual(location.startCount, starts + 1)
        location.answer = .home
        await gate.releaseAll()
        try await waitUntil("registered again") { location.startCount == starts + 2 }
        XCTAssertNil(reporter.notice)

        // Opting out while a retry waits leaves nothing monitored.
        location.answer = nil
        location.failMonitoring()
        location.failMonitoring()
        try await waitUntil("waiting again") { await gate.pending >= 1 }
        reporter.setEnabled(false)
        await gate.releaseAll()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(location.startCount, starts + 3)
        XCTAssertNil(location.monitored)
    }

    func testABackgroundWakeWaitsForADelayedRegistrationRetry() async throws {
        let location = FakePresenceLocation()
        let gate = SleepGate()
        // Polls pass quickly; only the registration retry is held.
        let (reporter, _) = try makeReporter(location: location, sleep: { duration in
            if duration == .seconds(1) { try await Task.sleep(for: .milliseconds(10)) } else { try await gate.sleep(duration) }
        })
        var finished = false
        let wake = Task { await reporter.backgroundRefresh(); finished = true }
        try await waitUntil("asked for the state") { location.stateRequests >= 1 }
        location.failMonitoring()
        location.failMonitoring()
        try await waitUntil("retry waiting") { await gate.pending == 1 }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(finished, "The wake waits for the retry")
        let starts = location.startCount
        location.answer = .home
        await gate.releaseAll()
        await wake.value
        XCTAssertEqual(location.startCount, starts + 1, "Registered again within the wake")
    }

    func testAPlaceFromBeforeLosingAlwaysIsNotSentWhenItComesBack() async throws {
        let location = FakePresenceLocation()
        let api = PresenceAPIRecorder()
        let (reporter, _) = try makeReporter(location: location, api: api)
        var target: PresenceReportTarget?
        reporter.target = { target }
        reporter.handle(.exited)
        XCTAssertNotNil(reporter.unsentState)

        location.authorization = .whenInUse
        reporter.handle(.authorizationChanged(.whenInUse))
        XCTAssertNil(reporter.unsentState)
        target = PresenceFixture.target
        location.authorization = .always
        location.answer = .home
        reporter.handle(.authorizationChanged(.always))
        try await waitUntil("fresh state") { await api.states == [.home] }
    }

    func testPermissionAndLocationFailuresShowNotices() async throws {
        let location = FakePresenceLocation(authorization: .denied)
        let (reporter, _) = try makeReporter(enabled: false, home: nil, location: location)
        reporter.setEnabled(true)
        XCTAssertEqual(reporter.notice, .locationDenied)
        XCTAssertEqual(reporter.notice?.message.key, "To report when you’re away, set Vesta’s location access to Always in iOS Settings.")

        reporter.handle(.authorizationChanged(.whenInUse))
        location.fix = .failure(.unavailable)
        location.authorization = .whenInUse
        reporter.handle(.authorizationChanged(.whenInUse))
        await reporter.setHomeHere()
        XCTAssertEqual(reporter.notice, .locationFailed)
        XCTAssertEqual(reporter.notice?.message.key, "Couldn’t use your location. Try again.")
        reporter.handle(.monitoringFailed)
        XCTAssertEqual(reporter.notice, .monitoringFailed)
        XCTAssertEqual(reporter.notice?.message.key, "Vesta can’t notice when you leave home.")
        XCTAssertFalse(reporter.notice?.offersOpenSettings == true)
        XCTAssertFalse(PresenceReporter.Notice.locationFailed.offersOpenSettings)
        XCTAssertFalse(PresenceReporter.Notice.optOutFailed.offersOpenSettings)
        XCTAssertFalse(PresenceReporter.Notice.saveFailed.offersOpenSettings)
        XCTAssertTrue(PresenceReporter.Notice.needsAlways.offersOpenSettings)
        reporter.handle(.authorizationChanged(.denied))
        XCTAssertEqual(reporter.notice, .locationDenied)
        XCTAssertTrue(reporter.notice?.offersOpenSettings == true)
        reporter.handle(.authorizationChanged(.notDetermined))
        XCTAssertEqual(reporter.authorization, .notDetermined)

        let whenInUse = FakePresenceLocation(authorization: .whenInUse)
        let (second, _) = try makeReporter(enabled: false, home: nil, location: whenInUse)
        second.setEnabled(true)
        XCTAssertEqual(second.notice, .needsAlways)
        XCTAssertEqual(whenInUse.alwaysRequests, 1)
    }

    func testUnpairKeepsTheOptInAndHomeButWatchesNothingUntilPairedAgain() async throws {
        let location = FakePresenceLocation()
        let api = PresenceAPIRecorder()
        let (reporter, store) = try makeReporter(location: location, api: api)
        reporter.target = { nil }
        reporter.stop(clearingOptIn: false)
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertTrue(reporter.hasHome)
        XCTAssertEqual(store.loadHome(), PresenceFixture.home)
        XCTAssertNil(location.monitored)

        // Neither a late crossing, a refresh, new access, nor a background wake starts it again.
        reporter.handle(.exited)
        reporter.refresh()
        reporter.handle(.authorizationChanged(.always))
        await reporter.backgroundRefresh()
        XCTAssertNil(location.monitored)
        XCTAssertNil(reporter.unsentState)

        // Nor does a relaunch, even if iOS still monitors the region.
        let left = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let relaunched = PresenceReporter(api: api, location: left, store: store)
        relaunched.settleUnpaired()
        XCTAssertTrue(relaunched.hasHome)
        XCTAssertNil(left.monitored)

        location.answer = .home
        reporter.target = { PresenceFixture.target }
        reporter.settleUnpaired()
        XCTAssertEqual(location.monitored?.home, PresenceFixture.home)
        try await waitUntil("the fresh place") { await api.states == [.home] }
    }

    func testPairingAgainWatchesEvenIfTheUnpairedMarkCannotBeRemovedYet() async throws {
        let location = FakePresenceLocation()
        let store = WritablePresenceStore()
        _ = store.update { $0.isEnabled = true }
        try store.saveHome(PresenceFixture.home)
        let reporter = PresenceReporter(api: PresenceAPIRecorder(), location: location, store: store)
        reporter.isAllowed = { true }
        reporter.stop(clearingOptIn: false)
        store.failWrites = true
        reporter.target = { PresenceFixture.target }
        reporter.settleUnpaired()
        XCTAssertEqual(location.monitored?.home, PresenceFixture.home)
        XCTAssertEqual(store.record.isUnpaired, true)

        // A relaunch before the mark is gone keeps the region iOS monitors.
        let kept = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let relaunched = PresenceReporter(api: PresenceAPIRecorder(), location: kept, store: store)
        relaunched.target = { PresenceFixture.target }
        relaunched.settleUnpaired()
        XCTAssertEqual(kept.stopCount, 0)
        XCTAssertFalse(relaunched.isUnpaired)

        store.failWrites = false
        reporter.refresh()
        XCTAssertNil(store.record.isUnpaired, "Removed on the next refresh")
        XCTAssertEqual(location.monitored?.home, PresenceFixture.home)

        // An unpair that can't be recorded changes nothing: a relaunch would watch the home of an unpaired iPhone.
        store.failWrites = true
        XCTAssertFalse(reporter.stop(clearingOptIn: false))
        XCTAssertFalse(reporter.isUnpaired)
        XCTAssertEqual(store.loadHome(), PresenceFixture.home)
        XCTAssertEqual(location.monitored?.home, PresenceFixture.home)
    }

    func testCoreLocationMappingAndInertSeam() async {
        XCTAssertEqual(CoreLocationPresenceProvider.map(.notDetermined), .notDetermined)
        XCTAssertEqual(CoreLocationPresenceProvider.map(.authorizedWhenInUse), .whenInUse)
        XCTAssertEqual(CoreLocationPresenceProvider.map(.authorizedAlways), .always)
        XCTAssertEqual(CoreLocationPresenceProvider.map(.denied), .denied)
        XCTAssertEqual(CoreLocationPresenceProvider.map(.restricted), .denied)
        XCTAssertEqual(CoreLocationPresenceProvider.presence(for: .inside), .home)
        XCTAssertEqual(CoreLocationPresenceProvider.presence(for: .outside), .away)
        XCTAssertNil(CoreLocationPresenceProvider.presence(for: .unknown))
        XCTAssertFalse(HomeLocation(latitude: 200, longitude: 0).isValid)

        let inert = InertPresenceLocation()
        inert.requestWhenInUse()
        inert.requestAlways()
        inert.startMonitoring(home: PresenceFixture.home, radius: 150)
        inert.requestState()
        inert.stopMonitoring()
        XCTAssertEqual(inert.authorization, .notDetermined)
        do {
            _ = try await inert.currentLocation()
            XCTFail("The inert seam has no location")
        } catch {}
    }
}

// MARK: - Wire, middleware and exchange

final class AlarmPresenceWireTests: XCTestCase {
    func testOnlyPresenceSessionHasTheShortReportTimeout() {
        let timeouts = HTTPSession.presenceReportTimeouts
        let sessions = HTTPSession.presenceReportSessions
        XCTAssertEqual(timeouts, [6, 7, 10])
        XCTAssertEqual(sessions.count, timeouts.count)
        let worstCase = timeouts.reduce(0, +) + TimeInterval((1...PresenceReporter.maxReportRetryAttempts).reduce(0, +))
        XCTAssertLessThanOrEqual(Duration.seconds(worstCase), PresenceReporter.drainBudget)
        for (index, (timeout, session)) in zip(timeouts, sessions).enumerated() {
            let config = session.configuration
            XCTAssertEqual(config.timeoutIntervalForRequest, timeout)
            XCTAssertEqual(config.timeoutIntervalForResource, timeout)
            XCTAssertGreaterThan(HTTPSession.shared.configuration.timeoutIntervalForRequest, timeout)
            XCTAssertGreaterThan(HTTPSession.featuresProbe.configuration.timeoutIntervalForRequest, timeout)
            XCTAssertFalse(config.httpShouldSetCookies)
            XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
            XCTAssertNil(config.httpCookieStorage)
            XCTAssertNil(config.urlCache)
            XCTAssertEqual(HTTPSession.presenceReportTimeout(forAttempt: index), timeout)
            XCTAssertTrue(HTTPSession.presenceReportSession(for: timeout) === session)
        }
        XCTAssertTrue(HTTPSession.presenceReportSession(for: 1) === sessions[0])
        XCTAssertTrue(HTTPSession.presenceReportSession(for: 99) === sessions[sessions.count - 1])
        XCTAssertEqual(HTTPSession.presenceReportTimeout(forAttempt: 99), timeouts[timeouts.count - 1])
    }

    func testReportPresenceUsesPresenceSessionAndPerAttemptTimeouts() async throws {
        let defaultClient = APIClient()
        for timeout in HTTPSession.presenceReportTimeouts {
            let resolved = await defaultClient.presenceTransport(timeout)
            let urlTransport = try XCTUnwrap(resolved as? URLSessionTransport)
            XCTAssertTrue(urlTransport.configuration.session === HTTPSession.presenceReportSession(for: timeout))
            XCTAssertFalse(urlTransport.configuration.session === HTTPSession.shared)
            XCTAssertEqual(urlTransport.configuration.session.configuration.timeoutIntervalForRequest, timeout)
            XCTAssertEqual(urlTransport.configuration.session.configuration.timeoutIntervalForResource, timeout)
        }

        let okJSON = #"{"ok":true,"device_id":"presence-token-id","state":"away","reported_at":2,"effective_armed":false}"#
        let general = PresenceTransport(json: okJSON)
        let presence = PresenceTransport(json: okJSON)
        let requestedTimeouts = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        let client = APIClient(transport: general, presenceTransport: { timeout in
            requestedTimeouts.withLock { $0.append(timeout) }
            return presence
        })
        for timeout in HTTPSession.presenceReportTimeouts {
            let result = try await client.reportPresence(.away, to: PresenceFixture.target, timeout: timeout)
            XCTAssertEqual(result.state, .away)
        }
        XCTAssertTrue(general.records.isEmpty, "reportPresence must not use the general transport")
        XCTAssertEqual(presence.records.count, HTTPSession.presenceReportTimeouts.count)
        XCTAssertEqual(requestedTimeouts.withLock { $0 }, HTTPSession.presenceReportTimeouts)
    }

    func testPresenceRetryAfterZeroPastDateAndOversized() async throws {
        let cases: [(String, TimeInterval)] = [
            ("0", 0),
            ("Thu, 01 Jan 1970 00:00:00 GMT", 0),
            ("99999", AlarmPresenceContract.maximumRetryAfter),
        ]
        for (header, expected) in cases {
            let client = APIClient(transport: PresenceTransport(status: 429, json: #"{"ok":false}"#, retryAfter: header))
            do {
                _ = try await client.reportPresence(.home, to: PresenceFixture.target)
                XCTFail("Expected retryable for \(header)")
            } catch {
                XCTAssertEqual(error as? PresenceReportFailure, .retryable(delay: expected), header)
            }
        }
    }

    func testUnknownFutureEnumValuesDegradeToUnknown() throws {
        let json = #"{"ok":true,"device_id":"d","state":"elsewhere","reported_at":1.5,"effective_armed":true,"extra":1}"#
        let result = try JSONDecoder().decode(AlarmPresenceResultWire.self, from: Data(json.utf8))
        XCTAssertEqual(result.state, .unknown)
        XCTAssertEqual(result.deviceId, "d")
        XCTAssertTrue(result.effectiveArmed)
        XCTAssertEqual(try JSONDecoder().decode(PresenceState.self, from: Data(#""away""#.utf8)), .away)
    }

    func testRequestCarriesOnlyTheState() throws {
        let data = try JSONEncoder().encode(AlarmPresenceRequestWire(state: .away))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? [String: String], ["state": "away"])
    }

    func testPresencePostUsesTheBoundDeviceTokenAndNoContractHeader() async throws {
        let transport = PresenceTransport(
            json: #"{"ok":true,"device_id":"presence-token-id","state":"away","reported_at":2,"effective_armed":false}"#
        )
        let client = APIClient(transport: transport)
        let result = try await client.reportPresence(.away, to: PresenceFixture.target)
        XCTAssertEqual(result.state, .away)
        let record = try XCTUnwrap(transport.records.first)
        XCTAssertEqual(record.path, AlarmPresenceContract.path)
        XCTAssertEqual(record.authorization, "Bearer presence-device-token")
        XCTAssertNil(record.contract)
        XCTAssertNil(record.cookie)
        XCTAssertEqual(record.body, ["state": "away"])
    }

    func testPresenceFailuresMapBeforeDecoding() async throws {
        let cases: [(Int, String?, PresenceReportFailure)] = [
            (404, nil, .retryable(delay: nil)), (401, nil, .retryable(delay: nil)), (403, nil, .retryable(delay: nil)),
            (400, nil, .rejected), (429, "7", .retryable(delay: 7)), (503, nil, .retryable(delay: nil)),
        ]
        for (status, retryAfter, expected) in cases {
            let client = APIClient(transport: PresenceTransport(status: status, json: #"{"ok":false}"#, retryAfter: retryAfter))
            do {
                _ = try await client.reportPresence(.home, to: PresenceFixture.target)
                XCTFail("Expected \(expected) for \(status)")
            } catch {
                XCTAssertEqual(error as? PresenceReportFailure, expected, "\(status)")
            }
        }
    }

    func testOnlyHestiasOwnCodesRefuseTheDeviceToken() async throws {
        let refusals = [
            (401, #"{"ok":false,"error":"auth_unauthenticated"}"#),
            (401, #"{"ok":false,"error":"device_token_revoked"}"#), (401, #"{"ok":false,"error":"device_token_rejected"}"#),
        ]
        let invalid = [(401, #"{"ok":false,"error":"device_token_invalid"}"#)]
        let notEnrolled = [
            (403, #"{"ok":false,"error":"auth_forbidden"}"#), (403, #"{"ok":false,"error":"alarm_device_forbidden"}"#),
            (403, #"{"ok":false,"error":"budget_forbidden"}"#),
        ]
        let ended = [(401, #"{"ok":false,"error":"device_token_expired"}"#)]
        let foreign = [
            (401, "<html>Unauthorized</html>"), (403, "<html>Forbidden</html>"), (401, "{}"),
            (403, #"{"ok":false,"error":"proxy_denied"}"#),
        ]
        for (responses, expected) in [(refusals, PresenceReportFailure.unauthorized), (invalid, .invalid),
                                      (notEnrolled, .forbidden), (ended, .expired), (foreign, .retryable(delay: nil))] {
            for (status, json) in responses {
                let client = APIClient(transport: PresenceTransport(status: status, json: json))
                do {
                    _ = try await client.reportPresence(.home, to: PresenceFixture.target)
                    XCTFail("Expected \(expected) for \(status)")
                } catch {
                    XCTAssertEqual(error as? PresenceReportFailure, expected, "\(status) \(json)")
                }
            }
        }
    }

    func testPresenceIsRefusedWithoutABindingOrAtAnotherOrigin() async throws {
        let transport = PresenceTransport()
        let mismatched = PresenceReportTarget(origin: PresenceFixture.origin, credential: PresenceFixture.credential)
        let middleware = BearerAuthMiddleware(presence: mismatched)
        let request = HTTPRequest(method: .post, scheme: "https", authority: "hestia.example:8443",
                                  path: AlarmPresenceContract.path)
        for (candidate, operationID) in [(middleware, Operations.ReportAlarmPresence.id),
                                         (BearerAuthMiddleware(), Operations.ReportAlarmPresence.id),
                                         (middleware, "otherOperation")] {
            do {
                _ = try await candidate.intercept(request, body: nil, baseURL: PresenceFixture.otherOrigin,
                                                  operationID: operationID) { request, body, url in
                    try await transport.send(request, body: body, baseURL: url, operationID: operationID)
                }
                XCTFail("Expected refusal")
            } catch {
                XCTAssertEqual(error as? PresenceReportFailure, .unauthorized)
            }
        }
        XCTAssertTrue(transport.records.isEmpty)
    }

    func testExchangeAsksForPresenceOnlyWhenOptedInWithTheAlarmContract() async throws {
        PresenceExchangeURLProtocol.bodies = []
        PresenceExchangeURLProtocol.contracts = []
        let configuration = HTTPSession.featuresProbeConfiguration
        configuration.protocolClasses = [PresenceExchangeURLProtocol.self]
        let api = GeneratedDevicePairingAPI(session: URLSession(configuration: configuration))
        let session = BoundSession(origin: PresenceFixture.origin, actor: "owner", token: "v2.presence.session")

        let optedIn = try await api.exchange(session: session, deviceName: "phone", priorToken: nil, presenceOptIn: true)
        XCTAssertEqual(optedIn.issuedPermissions, [Permission.presenceReport.rawValue])
        _ = try await api.exchange(session: session, deviceName: "phone", priorToken: nil)

        XCTAssertEqual(PresenceExchangeURLProtocol.bodies.count, 2)
        XCTAssertEqual(PresenceExchangeURLProtocol.bodies[0]["presence_opt_in"] as? Bool, true)
        XCTAssertNil(PresenceExchangeURLProtocol.bodies[1]["presence_opt_in"])
        XCTAssertEqual(PresenceExchangeURLProtocol.contracts, [AlarmPresenceContract.version, DelegatedBudgetContract.version])
    }

    func testCapabilitiesDecodeTheAlarmPermissions() {
        XCTAssertEqual(Permission(rawValue: "presence.report"), .presenceReport)
        XCTAssertEqual(Permission(rawValue: "alarm.view"), .alarmView)
        XCTAssertEqual(Permission(rawValue: "alarm.control"), .alarmControl)
    }
}

// MARK: - App integration

@MainActor
final class AlarmPresenceAppTests: XCTestCase {
    private struct Harness {
        let app: AppState
        let tokens: MemoryDeviceTokenStore
        let pairingAPI: PresencePairingStub
        let api: PresenceAPIRecorder
        let location: FakePresenceLocation
        let store: MemoryPresenceHomeStore
        let mock: MockHestiaAPI
    }

    private func makeHarness(
        token: StoredReceiptDeviceToken?, capabilities: Capabilities? = PresenceFixture.capabilities(presence: true),
        features: ServerFeatures = PresenceFixture.features, enabled: Bool = true, issuePresence: Bool = true,
        withHome: Bool = true, location: FakePresenceLocation = FakePresenceLocation(),
        scheduler: FakeScheduler = FakeScheduler(), connect: Bool = true, alarmAPI: (any AlarmAPI)? = nil,
        enrollmentPending: Bool = false, backgroundTasks: FakeBackgroundTasks = FakeBackgroundTasks(),
        tokenStore: (any DeviceTokenStoring)? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        eventRetryDelay: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) async throws -> Harness {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: PresenceFixture.origin, actor: "owner", token: "v2.presence.session")
        let tokens = MemoryDeviceTokenStore(token)
        let pairingAPI = PresencePairingStub(issuePresence: issuePresence)
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore ?? tokens, serverURL: { PresenceFixture.origin })
        let api = PresenceAPIRecorder()
        let store = MemoryPresenceHomeStore()
        store.isEnabled = enabled
        if enabled, withHome { try store.saveHome(PresenceFixture.home) }
        if enrollmentPending { store.update { $0.enrollmentPending = true } }
        let presence = PresenceReporter(api: api, location: location, store: store, scheduler: scheduler,
                                        backgroundTasks: backgroundTasks, sleep: sleep, now: now)
        let mock = MockHestiaAPI()
        await mock.setFeatures(features)
        if let capabilities { await mock.setCapabilities(capabilities) }
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session,
                           events: { _ in AsyncStream { $0.finish() } }, eventRetryDelay: eventRetryDelay,
                           presence: presence, alarmAPI: alarmAPI)
        if connect { await app.connect() }
        return Harness(app: app, tokens: tokens, pairingAPI: pairingAPI, api: api, location: location, store: store, mock: mock)
    }

    func testPresenceGrantShowsSettingsAndReportsWithTheExchangedToken() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        XCTAssertEqual(app.phase, .ready)
        XCTAssertTrue(app.showsPresenceSettings)
        XCTAssertNil(app.presenceOptInNotice)
        XCTAssertTrue(app.offersRotatingDevicePair)
        // The initial auth refresh asked iOS for the state.
        XCTAssertGreaterThanOrEqual(harness.location.stateRequests, 1)

        app.presence.handle(.exited)
        try await waitUntil("away report") { await harness.api.states == [.away] }
        let targets = await harness.api.targets
        XCTAssertEqual(targets, [PresenceFixture.target])

        app.enterForeground()
        try await waitUntil("foreground state request") { harness.location.stateRequests >= 2 }
        app.enterBackground()
    }

    func testWarmTransitionBeforeSettingsOrCapabilitiesIsDelivered() async throws {
        // No Settings screen and no capability load yet: authorization comes from CoreLocation itself.
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), connect: false)
        let app = harness.app
        XCTAssertNil(app.capabilities)
        XCTAssertTrue(app.presence.isMonitoringReady)
        app.presence.handle(.exited)
        try await waitUntil("delivered without Settings") { await harness.api.states == [.away] }
        XCTAssertNil(harness.app.presence.unsentState)
    }

    func testPlacePendingWithoutACredentialIsDeliveredWhenAccessResolves() async throws {
        let tokens = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: nil, connect: false)
        let app = harness.app
        app.presence.handle(.exited)
        try await waitUntil("kept pending") { harness.app.presence.unsentState == .away }
        let none = await harness.api.states
        XCTAssertEqual(none, [], "No credential yet: nothing sent, nothing marked done")

        try harness.tokens.save(tokens)
        await app.connect()
        try await waitUntil("delivered once access resolves") { await harness.api.states.contains(.away) }
        try await waitUntil("cleared") { harness.app.presence.unsentState == nil }
    }

    func testNoPermissionHidesTheSectionStopsReportingAndSendsNothing() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true),
                                            capabilities: PresenceFixture.capabilities(presence: false))
        let app = harness.app
        XCTAssertFalse(app.showsPresenceSettings)
        XCTAssertNil(app.presenceOptInNotice)
        XCTAssertFalse(app.presence.isEnabled, "Fail closed: a removed grant ends the opt-in")
        XCTAssertNil(harness.store.loadHome())
        app.presence.handle(.exited)
        app.presence.refresh()
        let calls = await harness.api.states
        XCTAssertEqual(calls, [])
        let optIns = await harness.pairingAPI.optIns
        XCTAssertFalse(optIns.contains(true))
    }

    func testCapabilitiesFromARoleKeepTheChoiceAndHestiasOwnListEndsIt() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        // What a 403 or 404 on the features probe leads to: no features, and grants from the role.
        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "owner"))
        await app.refresh()
        XCTAssertFalse(app.showsPresenceSettings)
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertTrue(harness.store.isEnabled)
        XCTAssertNotNil(harness.store.loadHome())
        XCTAssertNotNil(harness.location.monitored)
        XCTAssertNil(app.presence.pendingWithdrawal)
        // The exchange is unavailable, so the token waits in quarantine.
        XCTAssertNil(harness.tokens.load())
        XCTAssertEqual(harness.tokens.loadRollbackQuarantine().count, 1)
        app.presence.handle(.exited)
        let paused = await harness.api.states
        XCTAssertEqual(paused, [])

        let samples = harness.location.stateRequests
        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        XCTAssertTrue(app.showsPresenceSettings)
        XCTAssertGreaterThan(harness.location.stateRequests, samples, "The place may have changed during the pause")
        XCTAssertEqual(harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue), true)
        app.presence.handle(.exited)
        try await waitUntil("reported after the next good answer") { await harness.api.states.contains(.away) }
        let optIns = await harness.pairingAPI.optIns
        XCTAssertFalse(optIns.contains(false), "No exchange may drop presence.report")

        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: false))
        await app.refresh()
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertNil(harness.store.loadHome())
        XCTAssertNil(harness.location.monitored)
    }

    func testAFreshPairAfterAnExpiredTokenDoesNotInheritAnOlderEnrollment() async throws {
        let older = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.older-presence-token", tokenID: "older-id", expiresAt: .string("e")
        ))
        // Without Always this iPhone can't report, so only a token that is already enrolled may opt in.
        let harness = try await makeHarness(token: PresenceFixture.token(presence: false),
                                            location: FakePresenceLocation(authorization: .whenInUse), connect: false)
        harness.tokens.saveRollbackQuarantine([older])
        let app = harness.app
        await app.connect()
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertEqual(harness.tokens.loadRollbackQuarantine(), [older])
        let before = await harness.pairingAPI.optIns
        XCTAssertEqual(before, [])

        await harness.mock.setReceiptParseError(.expiredDeviceToken)
        _ = try? await XCTUnwrap(app.receiptsAPI).parseReceiptText("test", source: .paste)
        try await waitUntil("a fresh pair") { await harness.pairingAPI.optIns.count == 1 }
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns, [false])
        XCTAssertEqual(priors, [nil])
    }

    func testAPlaceFromBeforeAPauseIsNeverSentAfterIt() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.api.hold()
        app.presence.handle(.exited)
        try await waitUntil("the report is in flight") { await harness.api.isHeld }

        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "owner"))
        await app.refresh()
        XCTAssertNil(app.presence.unsentState)
        await harness.api.release()
        app.presence.handle(.entered)

        // A refused check in between does not end the pause, and crossings while capabilities are nil stay ignored.
        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilitiesError(.forbidden)
        await app.refresh()
        app.presence.handle(.exited)
        XCTAssertNil(app.presence.unsentState, "A crossing after a 403 while paused must not be recorded")

        let samples = harness.location.stateRequests
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        XCTAssertNotNil(harness.tokens.load())
        XCTAssertGreaterThan(harness.location.stateRequests, samples)
        XCTAssertNil(app.presence.unsentState)
        app.presence.handle(.determined(nil))
        XCTAssertNil(app.presence.unsentState, "An unknown answer must not bring back the old place")
        app.presence.handle(.determined(.home))
        try await waitUntil("the fresh place is sent") { app.presence.lastReported == .home }
        let states = await harness.api.states
        XCTAssertEqual(states, [.away, .home])
    }

    func testAServerWithSignInOffAlsoDropsAnUnsentPlace() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.api.hold()
        app.presence.handle(.exited)
        try await waitUntil("the report is in flight") { await harness.api.isHeld }
        // Real auth-off responses omit presence.report from installation_permissions: pause without wiping opt-in/home.
        await harness.mock.setCapabilities(Capabilities(installation: Permission.legacyAuthOffInstallation, isAuthOff: true))
        await app.refresh()
        await harness.api.release()
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertNotNil(harness.store.loadHome())
        XCTAssertNil(app.presence.unsentState)

        // Even a follow-up 403 while paused must not allow crossings to be recorded or posted.
        await harness.mock.setCapabilitiesError(.forbidden)
        await app.refresh()
        app.presence.handle(.entered)
        XCTAssertNil(app.presence.unsentState)
        let sentDuringPause = await harness.api.states
        XCTAssertEqual(sentDuringPause, [.away])

        let samples = harness.location.stateRequests
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        XCTAssertGreaterThan(harness.location.stateRequests, samples)
    }

    func testFeatureRollbackWithFailedCapabilitiesPausesAndNeverReplaysStaleAway() async throws {
        let capabilitiesOnly = ServerFeatures(authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false)
        for (rolledBackFeatures, capabilitiesError) in [
            (ServerFeatures.legacy, APIError.http(503)),
            (ServerFeatures.legacy, APIError.forbidden),
            (capabilitiesOnly, nil),
        ] as [(ServerFeatures, APIError?)] {
            let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
            let app = harness.app
            await harness.api.hold()
            app.presence.handle(.exited)
            try await waitUntil("the report is in flight") { await harness.api.isHeld }

            await harness.mock.setFeatures(rolledBackFeatures)
            if let capabilitiesError {
                await harness.mock.setCapabilitiesError(capabilitiesError)
            } else {
                await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
            }
            await app.refresh()
            XCTAssertNil(app.presence.unsentState, "Rollback must drop pending away (\(String(describing: capabilitiesError)))")
            await harness.api.release()
            app.presence.handle(.exited)
            XCTAssertNil(app.presence.unsentState, "Mid-outage crossings must stay ignored (\(String(describing: capabilitiesError)))")

            let samples = harness.location.stateRequests
            await harness.mock.setFeatures(PresenceFixture.features)
            await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
            await app.refresh()
            XCTAssertNotNil(harness.tokens.load())
            XCTAssertGreaterThan(harness.location.stateRequests, samples, "Recovery must ask CoreLocation for a fresh place")
            XCTAssertNil(app.presence.unsentState)
            app.presence.handle(.determined(.home))
            try await waitUntil("fresh home sent") { app.presence.lastReported == .home }
            let states = await harness.api.states
            XCTAssertEqual(states, [.away, .home], "Stale away must not replay before the fresh sample (\(String(describing: capabilitiesError)))")
        }
    }

    func testUnboundActiveTokenNeitherLeaksEnrollmentNorHidesQuarantinedEnrollment() async throws {
        func otherAccountToken(presence: Bool, id: String) -> StoredReceiptDeviceToken {
            let issued = (PresenceFixture.devicePermissions + (presence ? [.presenceReport] : [])).map(\.rawValue)
            return StoredReceiptDeviceToken(
                server: PresenceFixture.origin, provenance: .exchanged, actor: "other", owner: "other",
                ownerKey: "other-key", issuedPermissions: issued,
                lastUsableCeiling: PresenceFixture.devicePermissions.map(\.rawValue), deviceScope: .device,
                credential: ReceiptDeviceToken(token: "hdt1.\(id)", tokenID: id, expiresAt: .string("e"))
            )
        }

        // 1. Another account's enrolled token in the physical active slot must not enroll this account without Always.
        let otherEnrolled = otherAccountToken(presence: true, id: "other-enrolled")
        let leakHarness = try await makeHarness(token: otherEnrolled,
                                                location: FakePresenceLocation(authorization: .whenInUse),
                                                connect: false)
        await leakHarness.app.connect()
        let leakOptIns = await leakHarness.pairingAPI.optIns
        let leakPriors = await leakHarness.pairingAPI.priors
        XCTAssertEqual(leakOptIns, [false], "Another account's enrolled token must never leak presence.report")
        XCTAssertEqual(leakPriors, [nil])

        // 2. Another account's non-enrolled token in the active slot must not hide this account's quarantined enrollment.
        let otherPlain = otherAccountToken(presence: false, id: "other-plain")
        let ownQuarantined = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.own-quarantined", tokenID: "own-q", expiresAt: .string("e")
        ))
        let keepHarness = try await makeHarness(token: otherPlain,
                                                location: FakePresenceLocation(authorization: .whenInUse),
                                                connect: false)
        keepHarness.tokens.saveRollbackQuarantine([ownQuarantined])
        await keepHarness.app.connect()
        let keepOptIns = await keepHarness.pairingAPI.optIns
        let keepPriors = await keepHarness.pairingAPI.priors
        XCTAssertEqual(keepOptIns, [true], "This account's quarantined enrollment must stay enrolled")
        XCTAssertEqual(keepPriors, [ownQuarantined.credential.token])
    }

    func testARetiredTokenWithAnUnresolvedRotationJournalKeepsEnrollmentWithoutAlways() async throws {
        let prior = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.journal-prior", tokenID: "journal-prior-id", expiresAt: .string("e")
        ))
        let active = PresenceFixture.token(presence: false, credential: ReceiptDeviceToken(
            token: "hdt1.active-to-retire", tokenID: "active-retire-id", expiresAt: .string("e")
        ))
        let journal = RotationJournalRecord(
            state: .outcomeUnknown, server: PresenceFixture.origin, capturedActor: "owner",
            expectedOwnerKey: PresenceFixture.ownerKey, slotTokenID: prior.credential.tokenID, priorToken: prior
        )
        let harness = try await makeHarness(token: active,
                                            location: FakePresenceLocation(authorization: .whenInUse),
                                            connect: false)
        await harness.app.connect()
        try harness.tokens.saveRotationJournal([journal])

        await harness.mock.setReceiptParseError(.expiredDeviceToken)
        _ = try? await XCTUnwrap(harness.app.receiptsAPI).parseReceiptText("test", source: .paste)
        try await waitUntil("journal rotation runs") { await harness.pairingAPI.optIns.count == 1 }
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns, [true])
        XCTAssertEqual(priors, [prior.credential.token])
    }

    func testManualFreshPairingDoesNotEnrollWithoutAlwaysOrHome() async throws {
        for (authorization, withHome, label) in [
            (PresenceLocationAuthorization.whenInUse, true, "without Always"),
            (PresenceLocationAuthorization.always, false, "without a home"),
        ] {
            let harness = try await makeHarness(token: nil,
                                                withHome: withHome,
                                                location: FakePresenceLocation(authorization: authorization),
                                                connect: false)
            await harness.app.connect()
            try harness.tokens.clear()
            let beforeCount = await harness.pairingAPI.optIns.count
            let installed = try await harness.app.pairReceiptsByExchange()
            XCTAssertTrue(installed, "Manual fresh pair must install a new token (\(label))")
            let optIns = await harness.pairingAPI.optIns
            let priors = await harness.pairingAPI.priors
            XCTAssertEqual(optIns.count, beforeCount + 1, "Manual fresh pair must issue one exchange (\(label))")
            XCTAssertEqual(priors.last, .some(nil), "Manual pair must enter fresh issuance (\(label))")
            XCTAssertEqual(optIns.last, false, "Manual fresh pairing must not enroll a silent device \(label)")
        }
    }

    func testJournalRetryOfQuarantinedTokenAfterUnpairNeverRestoresPresenceWithoutAlways() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true),
                                            location: FakePresenceLocation(authorization: .whenInUse))
        let app = harness.app
        await harness.pairingAPI.failNextRevoke()
        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        XCTAssertTrue(app.presence.isUnpaired)
        XCTAssertEqual(harness.tokens.pending.count, 1)

        // A server rollback moves the pending revocation into rollback quarantine.
        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "owner"))
        await app.refresh()
        try await waitUntil("pending revocation moved to rollback quarantine") {
            !harness.tokens.loadRollbackQuarantine().isEmpty
        }

        // First recovery attempt fails after sending (leaving an .outcomeUnknown journal), then retry runs.
        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await harness.pairingAPI.failNext(with: .http(status: 503, code: nil))
        await app.refresh()
        XCTAssertEqual(harness.tokens.loadRotationJournal().map(\.state), [.outcomeUnknown])

        await app.refresh()
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns, [false, false], "Neither initial recovery nor journal retry may re-enroll after unpair")
        XCTAssertEqual(priors, [PresenceFixture.credential.token, PresenceFixture.credential.token])
    }

    func testPrePauseCoreLocationStateAnswerIsIgnoredAfterResume() async throws {
        let manager = SlowRegionManager()
        let provider = CoreLocationPresenceProvider(manager: manager)
        let api = PresenceAPIRecorder()
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(PresenceFixture.home)
        let reporter = PresenceReporter(api: api, location: provider, store: store, backgroundTasks: FakeBackgroundTasks())
        reporter.isAllowed = { true }
        reporter.target = { PresenceFixture.target }

        let firstRegion = try XCTUnwrap(manager.requested.first)
        manager.registered = [firstRegion]
        provider.locationManager(manager, didStartMonitoringFor: firstRegion)
        reporter.refresh()
        XCTAssertEqual(manager.stateRequested.map(\.identifier), [firstRegion.identifier])

        // Pause drops the in-flight state request; resume rotates the region identifier before resampling.
        reporter.pauseReporting()
        reporter.resumeReporting()
        XCTAssertEqual(manager.requested.count, 2)
        let secondRegion = try XCTUnwrap(manager.requested.last)
        XCTAssertNotEqual(firstRegion.identifier, secondRegion.identifier)

        // A delayed pre-pause .outside answer for the previous region must never reach report().
        provider.locationManager(manager, didDetermineState: .outside, for: firstRegion)
        XCTAssertNil(reporter.unsentState)
        let statesAfterStale = await api.states
        XCTAssertEqual(statesAfterStale, [])

        // The fresh region confirms and answers .inside -> only .home is sent.
        manager.registered = [secondRegion]
        provider.locationManager(manager, didStartMonitoringFor: secondRegion)
        XCTAssertEqual(manager.stateRequested.last?.identifier, secondRegion.identifier)
        provider.locationManager(manager, didDetermineState: .inside, for: secondRegion)
        try await waitUntil("fresh home sent from rotated region") { reporter.lastReported == .home }
        let finalStates = await api.states
        XCTAssertEqual(finalStates, [.home])

        // If Always access is lost during a pause, resumeReporting() must still invalidate the old region
        // so a delayed pre-pause .outside answer cannot reach report().
        reporter.pauseReporting()
        manager.auth = .authorizedWhenInUse
        provider.locationManagerDidChangeAuthorization(manager)
        reporter.resumeReporting()
        XCTAssertNil(provider.currentIdentifier, "Resume without Always must still invalidate the old region")
        provider.locationManager(manager, didDetermineState: .outside, for: secondRegion)
        XCTAssertNil(reporter.unsentState)
        let statesAfterDowngrade = await api.states
        XCTAssertEqual(statesAfterDowngrade, [.home])
    }

    func testDeviceTokenInvalidRollbackPausesEvenWhenQuarantineWriteFails() async throws {
        let backing = MemoryDeviceTokenStore(PresenceFixture.token(presence: true))
        let failingStore = FailingRollbackTokenStore(backing)
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), tokenStore: failingStore)
        let app = harness.app
        await harness.api.hold()
        app.presence.handle(.exited)
        try await waitUntil("the report is in flight") { await harness.api.isHeld }

        failingStore.failNextRollbackSave = true
        await harness.mock.setProbeError(APIError.http(503))
        await harness.mock.setReceiptParseError(.invalidDeviceToken)
        _ = try? await XCTUnwrap(app.receiptsAPI).parseReceiptText("test", source: .paste)
        XCTAssertTrue(app.presence.isPaused, "Rollback must still pause presence when quarantine save fails")
        XCTAssertNil(app.presence.unsentState, "Pending away must be dropped even on quarantine write failure")
        XCTAssertNotNil(app.receiptPairing.pairingNotice)
        XCTAssertTrue(backing.loadRollbackQuarantine().isEmpty)
        await harness.api.release()
        app.presence.handle(.exited)
        XCTAssertNil(app.presence.unsentState)

        // Re-authenticating as the same actor resets .pairAgain, yet activeCredential must still hide
        // the bearer whose quarantine write failed until recovery rotation promotes a replacement.
        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await harness.pairingAPI.hold()
        let loginTask = Task { await app.login(user: "owner", password: "fake-password") }
        try await waitUntil("recovery rotation held on re-auth") { await harness.pairingAPI.isHeld }
        XCTAssertNil(app.receiptPairing.credential(for: PresenceFixture.origin),
                     "Re-auth must not expose a token whose quarantine write threw before rotation completes")
        await harness.pairingAPI.release()
        await loginTask.value
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [true], "Recovery must rotate a token whose quarantine save threw")
        XCTAssertEqual(app.receiptPairing.status, .paired)

        // Unpairing the recovered replacement and pairing fresh must not reuse the superseded bearer as prior.
        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        let installed = try await app.pairReceiptsByExchange()
        XCTAssertTrue(installed)
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(priors.last, .some(nil), "Superseded in-memory rollback quarantine entry must be retired on promotion")
    }

    func testFailedUnpairClearRollsBackPendingRevocationAndKeepsReportingAcrossSessionExpiry() async throws {
        let backing = MemoryDeviceTokenStore(PresenceFixture.token(presence: true))
        let failingStore = FailingRollbackTokenStore(backing)
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), tokenStore: failingStore)
        let app = harness.app
        let unpairTarget = try XCTUnwrap(app.receiptUnpairTarget())
        backing.failNextClear()
        failingStore.failNextPendingRemoval = true
        do {
            try await app.unpairReceipts(unpairTarget)
            XCTFail("Expected storage error when clearing the active slot fails")
        } catch DevicePairingError.storage {
            // Expected failure before detachment completes; rollback removal also failed.
        }
        XCTAssertFalse(app.presence.isUnpaired)
        XCTAssertEqual(app.receiptPairing.status, .paired, "Failed unpair clear must restore .paired status once isRevoking ends")
        XCTAssertNotNil(app.receiptsAPI, "Receipt capture must stay available after a failed unpair clear")
        XCTAssertNotNil(backing.load())
        XCTAssertEqual(backing.pending.count, 1, "Simulated double failure leaves pending entry for cleanup")
        let staged = try XCTUnwrap(backing.pending.first)
        XCTAssertEqual(staged.fromExplicitUnpair, true)

        // Verify Codable backward/forward compatibility for the persisted fromExplicitUnpair marker.
        let encoded = try JSONEncoder().encode(staged)
        let decoded = try JSONDecoder().decode(StoredReceiptDeviceToken.self, from: encoded)
        XCTAssertEqual(decoded.fromExplicitUnpair, true)
        var legacyDict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyDict.removeValue(forKey: "fromExplicitUnpair")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyDict)
        let decodedLegacy = try JSONDecoder().decode(StoredReceiptDeviceToken.self, from: legacyData)
        XCTAssertNil(decodedLegacy.fromExplicitUnpair)

        // Simulate an app relaunch with a fresh ReceiptPairing/AppState backed by the same durable store.
        let relaunched = try await makeHarness(token: nil, tokenStore: failingStore)
        await relaunched.mock.setCapabilitiesError(.unauthorized)
        await relaunched.app.refresh()
        XCTAssertEqual(relaunched.app.phase, .needsAuth)
        try await waitUntil("orphaned pending entry cleaned up after relaunch without revoking active token") {
            backing.pending.isEmpty
        }
        XCTAssertNotNil(backing.load(), "Preserved credential must survive session expiry across relaunch")
        let revoked = await relaunched.pairingAPI.revokedTokens
        XCTAssertTrue(revoked.isEmpty, "Failed unpair must never revoke the preserved active bearer after relaunch")
        relaunched.app.presence.handle(.entered)
        try await waitUntil("preserved token reports in needsAuth after relaunch") {
            await relaunched.api.states == [.home]
        }
    }

    func testPendingRevocationRetryUsesReloadedAccountSwitchUpgradeInsteadOfStaleExplicitUnpairMarker() async throws {
        let older = PresenceFixture.token(presence: false, credential: ReceiptDeviceToken(
            token: "hdt1.older-detached", tokenID: "older-detached-id", expiresAt: .string("e")
        ))
        let active = PresenceFixture.token(presence: true)
        let backing = MemoryDeviceTokenStore(active)
        try backing.savePendingRevocations([older, active.withExplicitUnpair(true)])
        let harness = try await makeHarness(token: nil, connect: false, tokenStore: backing)
        await harness.mock.setCapabilitiesError(.unauthorized)
        await harness.pairingAPI.holdRevoke()
        await harness.app.connect()
        XCTAssertEqual(harness.app.phase, .needsAuth)
        try await waitUntil("older pending revocation is held") { await harness.pairingAPI.isRevokeHeld }

        // While the retry loop (which snapshotted both older and active with fromExplicitUnpair=true)
        // is awaiting older's revoke, another account signs in and upgrades active's pending entry to
        // fromExplicitUnpair=nil while clear fails, leaving active installed in the active slot.
        await harness.mock.setCapabilities(Capabilities(user: "second"))
        backing.failNextClear()
        await harness.app.login(user: "second", password: "fake-password")
        XCTAssertEqual(backing.load(), active, "Simulated clear failure keeps active in slot for retry")
        let upgraded = try XCTUnwrap(backing.pending.first(where: active.matchesBearer),
                                     "Upgraded pending entry for active must remain queued")
        XCTAssertNil(upgraded.fromExplicitUnpair,
                     "Account switch must upgrade the explicit-unpair marker to an executable revocation")

        // Releasing the first revoke lets the retry loop reach active; it must reload the upgraded entry
        // and finish detaching + revoking active rather than discarding it as a failed unpair.
        await harness.pairingAPI.releaseRevoke()
        try await waitUntil("upgraded account-switch revocation finishes detaching and revoking active") {
            backing.pending.isEmpty && backing.load() == nil
        }
        let revokedTokens = await harness.pairingAPI.revokedTokens
        XCTAssertEqual(revokedTokens, [older.credential.token, active.credential.token])
    }

    func testReconcileRotationDoesNotRepublishQuarantinedReplacement() async throws {
        let prior = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.prior-slot", tokenID: "slot-1", expiresAt: .string("e")
        ))
        let replacement = PresenceFixture.token(presence: true, credential: ReceiptDeviceToken(
            token: "hdt1.quarantined-replacement", tokenID: "slot-1", expiresAt: .string("e")
        ))
        let journal = RotationJournalRecord(
            state: .replaced, server: PresenceFixture.origin, capturedActor: "owner",
            expectedOwnerKey: PresenceFixture.ownerKey, slotTokenID: "slot-1",
            priorToken: prior, replacement: replacement
        )
        let backing = MemoryDeviceTokenStore(replacement)
        backing.saveRollbackQuarantine([replacement])
        try backing.saveRotationJournal([journal])
        let harness = try await makeHarness(token: nil, connect: false, tokenStore: backing)
        await harness.pairingAPI.hold()
        let connectTask = Task { await harness.app.connect() }
        try await waitUntil("recovery rotation held for quarantined replacement") {
            await harness.pairingAPI.isHeld
        }

        // reconcileRotation cleaned up the stale .replaced journal without republishing replacement
        // or dropping its quarantine entry, so recovery exchange started a fresh .sent rotation of replacement.
        XCTAssertEqual(backing.loadRotationJournal().map(\.state), [.sent])
        XCTAssertEqual(backing.loadRotationJournal().first?.priorToken, replacement)
        XCTAssertEqual(backing.loadRollbackQuarantine(), [replacement])
        XCTAssertNil(harness.app.receiptPairing.credential(for: PresenceFixture.origin))

        await harness.pairingAPI.release()
        await connectTask.value
        let priors = await harness.pairingAPI.priors
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(priors, [replacement.credential.token], "Recovery must rotate the quarantined replacement")
        XCTAssertEqual(optIns, [true])
        XCTAssertEqual(harness.app.receiptPairing.status, .paired)
    }

    func testFeatureRollbackWhileInNeedsAuthPausesAndRecoversWithoutReplayingStaleAway() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.mock.setCapabilitiesError(.unauthorized)
        await app.refresh()
        XCTAssertEqual(app.phase, .needsAuth)

        await harness.api.hold()
        app.presence.handle(.exited)
        try await waitUntil("away report in flight in needsAuth") { await harness.api.isHeld }

        await harness.mock.setFeatures(.legacy)
        app.enterForeground()
        try await waitUntil("rollback in needsAuth drops pending away") {
            app.presence.isPaused && app.presence.unsentState == nil
        }
        await harness.api.release()
        app.presence.handle(.entered)
        XCTAssertNil(app.presence.unsentState, "Crossings while paused in needsAuth stay ignored")

        let samples = harness.location.stateRequests
        await harness.mock.setFeatures(PresenceFixture.features)
        app.enterForeground()
        try await waitUntil("recovery in needsAuth unpauses and requests a fresh place") {
            !app.presence.isPaused && harness.location.stateRequests > samples
        }
        XCTAssertNil(app.presence.unsentState)
        app.presence.handle(.determined(.home))
        try await waitUntil("fresh home sent in needsAuth") { app.presence.lastReported == .home }
        let states = await harness.api.states
        XCTAssertEqual(states, [.away, .home], "Stale away must not replay after needsAuth rollback recovery")
    }

    func testFailedUnpairDuringAuthOffRestoresMonitoringAndPreservesEnrollmentAcrossRollback() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.mock.setCapabilities(Capabilities(installation: Permission.legacyAuthOffInstallation, isAuthOff: true))
        await app.refresh()
        XCTAssertTrue(app.presence.isPaused)

        let unpairTarget = try XCTUnwrap(app.receiptUnpairTarget())
        harness.tokens.failNextPendingSave()
        do {
            try await app.unpairReceipts(unpairTarget)
            XCTFail("Expected storage error when staging pending revocation fails")
        } catch DevicePairingError.storage {
            // Expected failure before detachment.
        }
        XCTAssertFalse(app.presence.isUnpaired, "Failed unpair before detach must clear isUnpaired")
        XCTAssertTrue(app.presence.isPaused, "Auth-off pause state must survive failed unpair restore")
        XCTAssertNotNil(harness.location.monitored, "Monitoring must resume after failed unpair")
        XCTAssertNotNil(harness.tokens.load(), "Active credential stays installed when staging fails")

        // A subsequent rollback + recovery must keep enrollment rather than dropping presence.report.
        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "owner"))
        await app.refresh()
        XCTAssertNil(harness.tokens.load())

        // A stale unpair tap captured before rollback must be a no-op (not set isUnpaired or clear isPaused).
        try await app.unpairReceipts(unpairTarget)
        XCTAssertFalse(app.presence.isUnpaired, "Stale unpair after rollback must not set isUnpaired")
        XCTAssertTrue(app.presence.isPaused, "Stale unpair after rollback must preserve isPaused")

        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [true], "Rollback recovery after failed unpair must keep enrollment")
    }

    func testDeviceTokenInvalidRollbackPausesPresenceEvenWhenProbeFails() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.api.hold()
        app.presence.handle(.exited)
        try await waitUntil("the report is in flight") { await harness.api.isHeld }

        await harness.mock.setProbeError(APIError.http(503))
        await harness.mock.setReceiptParseError(.invalidDeviceToken)
        _ = try? await XCTUnwrap(app.receiptsAPI).parseReceiptText("test", source: .paste)
        XCTAssertNil(app.presence.unsentState, "401 device_token_invalid rollback must drop pending away")
        await harness.api.release()
        app.presence.handle(.exited)
        XCTAssertNil(app.presence.unsentState, "Crossings stay ignored while quarantined after rollback")

        let samples = harness.location.stateRequests
        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        XCTAssertGreaterThan(harness.location.stateRequests, samples)
        app.presence.handle(.determined(.home))
        try await waitUntil("fresh home sent") { app.presence.lastReported == .home }
        let states = await harness.api.states
        XCTAssertEqual(states, [.away, .home])
    }

    func testSessionExpiryAfterAuthOffUnpausesActiveDeviceToken() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.mock.setCapabilities(Capabilities(installation: Permission.legacyAuthOffInstallation, isAuthOff: true))
        await app.refresh()
        app.presence.handle(.exited)
        XCTAssertNil(app.presence.unsentState, "Paused during auth-off")

        // Auth turns back on with an expired session (401): active enrolled device token stays live in .needsAuth.
        let samples = harness.location.stateRequests
        await harness.mock.setCapabilitiesError(.unauthorized)
        await app.refresh()
        XCTAssertEqual(app.phase, .needsAuth)
        XCTAssertGreaterThan(harness.location.stateRequests, samples, "Resume must sample CoreLocation on .needsAuth")
        app.presence.handle(.entered)
        try await waitUntil("crossing delivered after 401 session expiry") { await harness.api.states == [.home] }
    }

    func testAFailedProbeKeepsEverythingAndAFirstConnectionCanRetry() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.mock.setProbeError(APIError.http(503))
        await app.refresh()
        XCTAssertEqual(app.phase, .ready)
        XCTAssertTrue(app.showsPresenceSettings)
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertNotNil(harness.tokens.load())

        await app.connect()
        XCTAssertEqual(app.phase, .failed(.http(503)))
        XCTAssertTrue(app.presence.isEnabled)
        await harness.mock.setFeatures(PresenceFixture.features)
        await app.connect()
        XCTAssertEqual(app.phase, .ready)
        XCTAssertTrue(app.showsPresenceSettings)
        XCTAssertTrue(app.presence.isEnabled)
    }

    func testAnEnrolledIPhoneWithoutAlwaysStaysEnrolledAfterARollback() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true),
                                            location: FakePresenceLocation(authorization: .whenInUse))
        let app = harness.app
        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "owner"))
        await app.refresh()
        XCTAssertNil(harness.tokens.load())

        await harness.mock.setFeatures(PresenceFixture.features)
        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await app.refresh()
        XCTAssertEqual(harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue), true)
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [true])
    }

    func testAnotherAccountOnAnOlderServerStillEndsTheChoice() async throws {
        let harness = try await makeHarness(token: nil)
        let app = harness.app
        XCTAssertTrue(app.saveAndConnect(PresenceFixture.origin.absoluteString))
        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "second"))
        await app.login(user: "second", password: "fake-password")
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertNil(harness.store.loadHome())
        XCTAssertNil(harness.location.monitored)
    }

    func testOlderServerHidesTheSectionWithoutCalls() async throws {
        let harness = try await makeHarness(token: nil, capabilities: nil, features: .legacy)
        let app = harness.app
        XCTAssertFalse(app.showsPresenceSettings)
        XCTAssertNil(app.presenceOptInNotice)
        app.presence.handle(.exited)
        let calls = await harness.api.states
        XCTAssertEqual(calls, [])
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [])
    }

    func testOptInWithANarrowTokenShowsTheUnpairNoticeAndAFreshPairRequestsPresence() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: false))
        let app = harness.app
        XCTAssertTrue(app.showsPresenceSettings)
        XCTAssertEqual(app.presenceOptInNotice?.key,
                       "Unpair this phone and pair it again so it can report presence.")
        XCTAssertFalse(app.offersRotatingDevicePair, "A rotation cannot add presence.report")
        app.presence.handle(.exited)
        let beforeCalls = await harness.api.states
        XCTAssertEqual(beforeCalls, [], "No presence credential, no report")

        let target = try XCTUnwrap(app.receiptUnpairTarget())
        try await app.unpairReceipts(target)
        XCTAssertTrue(app.presence.isEnabled, "Unpair keeps the opt-in for the next pairing")
        XCTAssertTrue(app.presence.hasHome)
        XCTAssertNil(harness.location.monitored)
        XCTAssertEqual(app.presenceOptInNotice?.key, "Pair this phone so it can report presence.")

        try await app.pairReceiptsByExchange()
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns.last, true, "Pairing by hand still asks for presence")
        XCTAssertEqual(priors.last, .some(nil))
        XCTAssertEqual(harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue), true)
        XCTAssertNil(app.presenceOptInNotice)
    }

    func testRefusedReportAsksForANewPairing() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        await harness.api.fail(with: [.unauthorized])
        harness.app.presence.handle(.exited)
        try await waitUntil("refused") { harness.app.presence.reportingRefused }
        XCTAssertEqual(harness.app.presenceOptInNotice?.key,
                       "Unpair this phone and pair it again so it can report presence.")
    }

    func testAReportThatMeetsAnExpiredTokenPairsAfreshAndReportsTheCurrentPlace() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        let app = harness.app
        app.enterForeground()
        await harness.api.fail(with: [.expired])
        app.presence.handle(.exited)
        location.answer = .home
        try await waitUntil("the current place with the fresh token") { app.presence.lastReported == .home }
        await app.deviceDenialFollowUp?.value

        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns, [true])
        XCTAssertEqual(priors, [nil], "hestia can't rotate a token that has ended")
        let targets = await harness.api.targets
        XCTAssertEqual(targets.first, PresenceFixture.target)
        XCTAssertEqual(targets.last?.credential.token, "fresh-token-1")
        XCTAssertFalse(app.presence.reportingRefused)
        XCTAssertNil(app.presenceOptInNotice)
        app.enterBackground()
    }

    func testATokenThatExpiredInTheBackgroundIsReplacedOnReturn() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        let app = harness.app
        app.enterBackground()
        await harness.api.fail(with: [.expired, .expired])
        app.presence.handle(.exited)
        try await waitUntil("refused") { app.presence.reportingRefused }
        XCTAssertNil(app.deviceDenialFollowUp, "iOS could cut a pairing off in the background")
        XCTAssertEqual(harness.tokens.load(), PresenceFixture.token(presence: true))

        location.answer = .home
        app.enterForeground()
        try await waitUntil("the current place with the fresh token") { app.presence.lastReported == .home }
        let states = await harness.api.states
        XCTAssertEqual(states, [.away, .home, .home])
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [true])
        app.enterBackground()
    }

    func testATokenPairedByHandDuringTheCheckIsNotReplacedAgain() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        let app = harness.app
        let asked = location.stateRequests
        app.enterForeground()
        try await waitUntil("the foreground's own check") { location.stateRequests > asked }
        await harness.mock.setHoldCapabilities()
        await harness.api.fail(with: [.expired])
        app.presence.handle(.exited)
        try await waitUntil("the check after the refusal") { await harness.mock.isCapabilitiesHeld }
        XCTAssertNil(harness.tokens.load())

        location.answer = .home
        try await app.pairReceiptsByExchange()
        XCTAssertEqual(harness.tokens.load()?.credential.token, "fresh-token-1")
        try await waitUntil("the current place with the token paired by hand") { app.presence.lastReported == .home }
        await harness.mock.releaseCapabilities()
        await app.deviceDenialFollowUp?.value

        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [true])
        XCTAssertEqual(harness.tokens.load()?.credential.token, "fresh-token-1")
        app.enterBackground()
    }

    func testWhatTheUserDoesDuringTheCheckDecidesTheReplacement() async throws {
        for signsOut in [true, false] {
            let location = FakePresenceLocation()
            let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
            let app = harness.app
            let asked = location.stateRequests
            app.enterForeground()
            try await waitUntil("the foreground's own check") { location.stateRequests > asked }
            await harness.mock.setHoldCapabilities()
            await harness.api.fail(with: [.expired])
            app.presence.handle(.exited)
            try await waitUntil("the check after the refusal") { await harness.mock.isCapabilitiesHeld }

            if signsOut { await app.signOut() } else { app.setPresenceEnabled(false) }
            await harness.mock.releaseCapabilities()
            await app.deviceDenialFollowUp?.value
            let optIns = await harness.pairingAPI.optIns
            XCTAssertEqual(optIns, signsOut ? [] : [false])
            XCTAssertEqual(harness.tokens.load() == nil, signsOut)
            app.enterBackground()
        }
    }

    func testATokenThatEndedWithTheSignInIsReplacedAfterTheNextOne() async throws {
        for isRemoved in [false, true] {
            let location = FakePresenceLocation()
            let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
            let app = harness.app
            if isRemoved {
                await harness.api.fail(with: [.forbidden])
                app.presence.handle(.exited)
                try await waitUntil("refused") { app.presence.reportingRefused }
            }
            await harness.mock.setCapabilitiesError(.unauthorized)
            await app.refresh()
            XCTAssertEqual(app.phase, .needsAuth)

            await harness.api.fail(with: [.expired])
            location.answer = .home
            app.enterForeground()
            try await waitUntil("the token has ended") { harness.tokens.load() == nil }
            let early = await harness.pairingAPI.optIns
            XCTAssertEqual(early, [], "Pairing needs the sign-in")

            await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
            await app.login(user: "owner", password: "fake-password")
            let optIns = await harness.pairingAPI.optIns
            XCTAssertEqual(optIns, [!isRemoved])
            if !isRemoved {
                try await waitUntil("the current place with the fresh token") { app.presence.lastReported == .home }
            }
            app.enterBackground()
        }
    }

    func testOptingInAnewAfterARemovalEnrollsAgain() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.api.fail(with: [.forbidden])
        app.presence.handle(.exited)
        try await waitUntil("refused") { app.presence.reportingRefused }
        XCTAssertTrue(app.presence.isRemoved)

        app.setPresenceEnabled(false)
        try await waitUntil("a token without presence") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == false
        }
        app.setPresenceEnabled(true)
        await app.setPresenceHome()
        try await waitUntil("enrolled again") { await harness.pairingAPI.optIns.last == true }
        XCTAssertFalse(app.presence.isRemoved)
    }

    func testATokenReplacedByReceiptsReportsTheCurrentPlaceAtOnce() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        location.answer = .home
        await harness.mock.setReceiptParseError(.expiredDeviceToken)
        _ = try? await XCTUnwrap(harness.app.receiptsAPI).parseReceiptText("test", source: .paste)
        try await waitUntil("the new enrollment has a place") { harness.app.presence.lastReported == .home }
        let targets = await harness.api.targets
        XCTAssertEqual(targets.last?.credential.token, "fresh-token-1")
    }

    func testARemovedIPhoneStaysOutOfTheAlarmWhenItsTokenExpires() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        let app = harness.app
        let asked = location.stateRequests
        app.enterForeground()
        try await waitUntil("foreground's own check") { location.stateRequests > asked }
        // Removed on the web: hestia keeps the token for the budget and takes no more reports from it.
        await harness.api.fail(with: [.forbidden])
        app.presence.handle(.exited)
        try await waitUntil("refused") { app.presence.reportingRefused }
        XCTAssertNil(app.deviceDenialFollowUp)

        // hestia checks the end of a token before its permissions, so later it only says that the token has ended.
        await harness.api.fail(with: [.expired])
        app.presence.allowRefusedRetry()
        app.presence.handle(.entered)
        try await waitUntil("a fresh token") { harness.tokens.load()?.credential.token == "fresh-token-1" }
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [false])
        XCTAssertEqual(app.presenceOptInNotice?.key,
                       "Unpair this phone and pair it again so it can report presence.")

        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        try await app.pairReceiptsByExchange()
        let afterPairing = await harness.pairingAPI.optIns
        XCTAssertEqual(afterPairing, [false, true])
        XCTAssertFalse(app.presence.isRemoved)
        XCTAssertNil(app.presenceOptInNotice)
        app.enterBackground()
    }

    func testARemovedIPhoneStillShowsUnpairNoticeAfterRelaunch() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.api.fail(with: [.forbidden])
        app.presence.handle(.exited)
        try await waitUntil("refused") { app.presence.reportingRefused }
        XCTAssertTrue(app.presence.isRemoved)
        XCTAssertNil(app.presence.withdrawal)
        XCTAssertEqual(app.presenceOptInNotice?.key,
                       "Unpair this phone and pair it again so it can report presence.")
        XCTAssertFalse(app.offersRotatingDevicePair)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.relaunch.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: PresenceFixture.origin, actor: "owner", token: "v2.presence.session")
        let relaunchedTokens = MemoryDeviceTokenStore(PresenceFixture.token(presence: true))
        let relaunchedPairing = ReceiptPairing(api: PresencePairingStub(issuePresence: true),
                                               store: relaunchedTokens, serverURL: { PresenceFixture.origin })
        let relaunchedPresence = PresenceReporter(api: PresenceAPIRecorder(),
                                                  location: FakePresenceLocation(), store: harness.store)
        let relaunched = AppState(api: harness.mock, receiptPairing: relaunchedPairing, sessionStore: session,
                                  events: { _ in AsyncStream { $0.finish() } }, presence: relaunchedPresence)
        await relaunched.connect()

        XCTAssertFalse(relaunched.presence.reportingRefused)
        XCTAssertTrue(relaunched.presence.isRemoved)
        XCTAssertEqual(relaunched.presenceOptInNotice?.key,
                       "Unpair this phone and pair it again so it can report presence.")
        XCTAssertFalse(relaunched.offersRotatingDevicePair,
                       "A rotation keeps presence.report stripped after a remote removal")
    }

    func testForegroundExpiryRetriesTransientRefresh() async throws {
        let location = FakePresenceLocation()
        let retryCounter = RetryDelayGate()
        let harness = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location,
            eventRetryDelay: { _ in await retryCounter.wait() }
        )
        let app = harness.app
        let asked = location.stateRequests
        app.enterForeground()
        try await waitUntil("foreground's own check") { location.stateRequests > asked }
        await harness.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness.mock.setCapabilitiesError(.http(503))
        await harness.api.fail(with: [.expired])
        location.answer = .home
        app.presence.handle(.exited)
        try await waitUntil("retry pause reached after transient refresh failure") { await retryCounter.isWaiting }
        XCTAssertNil(harness.tokens.load(), "An ended token is cleared immediately on today's contract")
        XCTAssertEqual(app.receiptPairing.status, .pairAgain)
        XCTAssertFalse(app.hasBoundDeviceForSettings)

        await harness.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await retryCounter.release()
        try await waitUntil("replacement reports current place") { app.presence.lastReported == .home }
        await app.deviceDenialFollowUp?.value
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(priors, [nil])
        XCTAssertEqual(harness.tokens.load()?.credential.token, "fresh-token-1")
        XCTAssertEqual(app.receiptPairing.status, .paired)
        app.enterBackground()
    }

    func testForegroundExpiryRetriesTransientExchangeTwiceThenSucceeds() async throws {
        let location = FakePresenceLocation()
        let retryCounter = RetryDelayGate()
        let harness = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location,
            eventRetryDelay: { _ in await retryCounter.wait() }
        )
        let app = harness.app
        let asked = location.stateRequests
        app.enterForeground()
        try await waitUntil("foreground's own check") { location.stateRequests > asked }
        await harness.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness.pairingAPI.failQueue(with: [.http(status: 503, code: nil), .http(status: 503, code: nil)])
        await harness.api.fail(with: [.expired])
        location.answer = .home
        app.presence.handle(.exited)
        try await waitUntil("first retry pause") {
            let waits = await retryCounter.waits
            let waiting = await retryCounter.isWaiting
            return waits == 1 && waiting
        }
        XCTAssertNil(harness.tokens.load())
        XCTAssertEqual(app.receiptPairing.status, .pairAgain)

        await retryCounter.release()
        try await waitUntil("second retry pause") {
            let waits = await retryCounter.waits
            let waiting = await retryCounter.isWaiting
            return waits == 2 && waiting
        }
        await retryCounter.release()
        try await waitUntil("replacement reports current place") { app.presence.lastReported == .home }
        await app.deviceDenialFollowUp?.value
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(priors, [nil, nil, nil])
        XCTAssertEqual(harness.tokens.load()?.credential.token, "fresh-token-3")
        XCTAssertEqual(app.receiptPairing.status, .paired)
        app.enterBackground()
    }

    func testForegroundExpiryStopsOnNonTransientExchangeRefusal() async throws {
        for refusal in [DeviceExchangeError.http(status: 403, code: "budget_forbidden"),
                        DeviceExchangeError.http(status: 401, code: nil)] {
            let location = FakePresenceLocation()
            let retryCounter = RetryDelayGate()
            let harness = try await makeHarness(
                token: PresenceFixture.token(presence: true), location: location,
                eventRetryDelay: { _ in await retryCounter.wait() }
            )
            let app = harness.app
            let asked = location.stateRequests
            app.enterForeground()
            try await waitUntil("foreground's own check") { location.stateRequests > asked }
            await harness.pairingAPI.endPrior(PresenceFixture.credential.token)
            await harness.pairingAPI.failQueue(with: [refusal])
            await harness.api.fail(with: [.expired])
            app.presence.handle(.exited)
            try await waitUntil("exchange attempted once") { await !harness.pairingAPI.priors.isEmpty }
            await app.deviceDenialFollowUp?.value
            let waits = await retryCounter.waits
            let priors = await harness.pairingAPI.priors
            XCTAssertEqual(waits, 0)
            XCTAssertEqual(priors, [nil])
            XCTAssertNil(harness.tokens.load())
            app.enterBackground()
        }
    }

    func testForegroundExpiryCapsTransientRetries() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location,
            eventRetryDelay: { _ in }
        )
        let app = harness.app
        let asked = location.stateRequests
        app.enterForeground()
        try await waitUntil("foreground's own check") { location.stateRequests > asked }
        await harness.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness.pairingAPI.failQueue(with: Array(repeating: .http(status: 503, code: nil), count: 10))
        await harness.api.fail(with: [.expired])
        app.presence.handle(.exited)
        try await waitUntil("follow-up started") { app.deviceDenialFollowUp != nil }
        await app.deviceDenialFollowUp?.value
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(priors, Array(repeating: nil, count: AppState.maxDeviceDenialRetries + 1))
        XCTAssertNil(harness.tokens.load())
        app.enterBackground()
    }

    func testForegroundExpiryRetryStopsOnManualPairingAndBackground() async throws {
        // Subcase 1: manual pairing during retry sleep supersedes follow-up without a second exchange.
        let location1 = FakePresenceLocation()
        let retryCounter1 = RetryDelayGate()
        let harness1 = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location1,
            eventRetryDelay: { _ in await retryCounter1.wait() }
        )
        let app1 = harness1.app
        let asked1 = location1.stateRequests
        app1.enterForeground()
        try await waitUntil("foreground's own check 1") { location1.stateRequests > asked1 }
        await harness1.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness1.pairingAPI.failQueue(with: [.http(status: 503, code: nil)])
        await harness1.api.fail(with: [.expired])
        app1.presence.handle(.exited)
        try await waitUntil("retry pause 1") { await retryCounter1.isWaiting }
        try await app1.pairReceiptsByExchange()
        let countAfterManual = await harness1.pairingAPI.priors.count
        XCTAssertEqual(harness1.tokens.load()?.credential.token, "fresh-token-2")
        await retryCounter1.release()
        await app1.deviceDenialFollowUp?.value
        let finalCount1 = await harness1.pairingAPI.priors.count
        XCTAssertEqual(finalCount1, countAfterManual)
        app1.enterBackground()

        // Subcase 2: entering background cancels pending retry sleep without starting another exchange.
        let location2 = FakePresenceLocation()
        let retryCounter2 = RetryDelayGate()
        let harness2 = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location2,
            eventRetryDelay: { _ in await retryCounter2.wait() }
        )
        let app2 = harness2.app
        let asked2 = location2.stateRequests
        app2.enterForeground()
        try await waitUntil("foreground's own check 2") { location2.stateRequests > asked2 }
        await harness2.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness2.pairingAPI.failQueue(with: [.http(status: 503, code: nil)])
        await harness2.api.fail(with: [.expired])
        app2.presence.handle(.exited)
        try await waitUntil("retry pause 2") { await retryCounter2.isWaiting }
        let followUp2 = app2.deviceDenialFollowUp
        app2.enterBackground()
        await retryCounter2.release()
        await followUp2?.value
        let finalCount2 = await harness2.pairingAPI.priors.count
        XCTAssertEqual(finalCount2, 1)
    }

    func testEnteringBackgroundMidExchangeFinishesInFlightAttemptWithoutRetrying() async throws {
        // Subcase 1: fresh exchange after expiry completes even when the app enters background mid-flight.
        let location1 = FakePresenceLocation()
        let harness1 = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location1
        )
        let app1 = harness1.app
        let asked1 = location1.stateRequests
        app1.enterForeground()
        try await waitUntil("foreground's own check 1") { location1.stateRequests > asked1 }
        await harness1.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness1.pairingAPI.hold()
        await harness1.api.fail(with: [.expired])
        app1.presence.handle(.exited)
        try await waitUntil("fresh exchange held") { await harness1.pairingAPI.isHeld }
        let followUp1 = app1.deviceDenialFollowUp
        app1.enterBackground()
        await harness1.pairingAPI.release()
        await followUp1?.value
        let priors1 = await harness1.pairingAPI.priors
        XCTAssertEqual(priors1, [nil])
        XCTAssertEqual(harness1.tokens.load()?.credential.token, "fresh-token-1")
        XCTAssertEqual(app1.receiptPairing.status, .paired)

        // Subcase 2: transient failure after entering background stops cleanly without sleeping or retrying.
        let location2 = FakePresenceLocation()
        let retryCounter2 = RetryDelayGate()
        let harness2 = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location2,
            eventRetryDelay: { _ in await retryCounter2.wait() }
        )
        let app2 = harness2.app
        let asked2 = location2.stateRequests
        app2.enterForeground()
        try await waitUntil("foreground's own check 2") { location2.stateRequests > asked2 }
        await harness2.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness2.pairingAPI.hold()
        await harness2.pairingAPI.failQueue(with: [.http(status: 503, code: nil)])
        await harness2.api.fail(with: [.expired])
        app2.presence.handle(.exited)
        try await waitUntil("failing exchange held") { await harness2.pairingAPI.isHeld }
        let followUp2 = app2.deviceDenialFollowUp
        app2.enterBackground()
        await harness2.pairingAPI.release()
        await followUp2?.value
        let waits2 = await retryCounter2.waits
        let priors2 = await harness2.pairingAPI.priors
        XCTAssertEqual(waits2, 0)
        XCTAssertEqual(priors2, [nil])
        XCTAssertNil(harness2.tokens.load())

        // Subcase 3: 403 rotation finishes even when the app enters background mid-flight.
        let location3 = FakePresenceLocation()
        let narrowCaps = Capabilities(
            user: "owner", installation: [.presenceReport],
            ownBudget: .init(permissions: [.budgetReceiptsAdd], canView: false, canUseReceipts: true, canManageDevices: false),
            householdAvailable: true
        )
        let narrowToken = StoredReceiptDeviceToken(
            server: PresenceFixture.origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: PresenceFixture.ownerKey,
            issuedPermissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue],
            lastUsableCeiling: [Permission.budgetReceiptsAdd.rawValue], deviceScope: .device,
            credential: PresenceFixture.credential
        )
        let harness3 = try await makeHarness(
            token: narrowToken, capabilities: narrowCaps, location: location3
        )
        let app3 = harness3.app
        let asked3 = location3.stateRequests
        app3.enterForeground()
        try await waitUntil("foreground's own check 3") { location3.stateRequests > asked3 }
        await harness3.mock.setCapabilities(PresenceFixture.capabilities(presence: true))
        await harness3.pairingAPI.hold()
        await harness3.mock.setReceiptParseError(.forbidden)
        _ = try? await XCTUnwrap(app3.receiptsAPI).parseReceiptText("test", source: .paste)
        try await waitUntil("rotation held") { await harness3.pairingAPI.isHeld }
        let followUp3 = app3.deviceDenialFollowUp
        app3.enterBackground()
        await harness3.pairingAPI.release()
        await followUp3?.value
        let priors3 = await harness3.pairingAPI.priors
        XCTAssertEqual(priors3, [PresenceFixture.credential.token])
        XCTAssertEqual(harness3.tokens.load()?.credential.token, "fresh-token-1")
    }

    func testRelaunchAfterUnfinishedExpiryReplacementPairsAfresh() async throws {
        let location = FakePresenceLocation()
        let retryCounter = RetryDelayGate()
        let harness = try await makeHarness(
            token: PresenceFixture.token(presence: true), location: location,
            eventRetryDelay: { _ in await retryCounter.wait() }
        )
        let app = harness.app
        let asked = location.stateRequests
        app.enterForeground()
        try await waitUntil("foreground's own check") { location.stateRequests > asked }
        await harness.pairingAPI.endPrior(PresenceFixture.credential.token)
        await harness.pairingAPI.failQueue(with: [.http(status: 503, code: nil)])
        await harness.api.fail(with: [.expired])
        app.presence.handle(.exited)
        try await waitUntil("retry pause before relaunch") { await retryCounter.isWaiting }
        XCTAssertNil(harness.tokens.load(), "Ended token is already cleared before relaunch")

        // Relaunch with the persisted stores after the unfinished replacement.
        app.enterBackground()
        await retryCounter.release()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.relaunch.expiry.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: PresenceFixture.origin, actor: "owner", token: "v2.presence.session")
        let relaunchedPairingAPI = PresencePairingStub(issuePresence: true)
        await relaunchedPairingAPI.endPrior(PresenceFixture.credential.token)
        let relaunchedPairing = ReceiptPairing(api: relaunchedPairingAPI, store: harness.tokens,
                                               serverURL: { PresenceFixture.origin })
        let relaunchedPresence = PresenceReporter(api: PresenceAPIRecorder(),
                                                  location: FakePresenceLocation(), store: harness.store)
        let relaunched = AppState(api: harness.mock, receiptPairing: relaunchedPairing, sessionStore: session,
                                  events: { _ in AsyncStream { $0.finish() } }, presence: relaunchedPresence)
        await relaunched.connect()

        let priors = await relaunchedPairingAPI.priors
        XCTAssertEqual(priors, [nil])
        XCTAssertEqual(harness.tokens.load()?.credential.token, "fresh-token-1")
        XCTAssertEqual(relaunched.receiptPairing.status, .paired)
    }

    func testARemovedIPhoneDoesNotRejoinThroughReceiptsOrALaterForeground() async throws {
        for removedHere in [true, false] {
            let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
            let app = harness.app
            if removedHere {
                app.presence.recordWithdrawal(of: PresenceFixture.credential.tokenID, for: Self.account)
            } else {
                await harness.api.fail(with: [.forbidden])
                app.presence.handle(.exited)
                try await waitUntil("refused") { app.presence.reportingRefused }
            }
            // Today's server clears the ended token and pairs afresh without sending prior_token.
            await harness.pairingAPI.endPrior(PresenceFixture.credential.token)
            await harness.mock.setReceiptParseError(.expiredDeviceToken)
            _ = try? await XCTUnwrap(app.receiptsAPI).parseReceiptText("test", source: .paste)
            try await waitUntil("a fresh token") { harness.tokens.load()?.credential.token == "fresh-token-1" }
            XCTAssertNil(app.presence.withdrawal, "It named the token that ended")

            try harness.tokens.clear()
            await app.refresh()
            let optIns = await harness.pairingAPI.optIns
            XCTAssertEqual(optIns, [false, false], removedHere ? "Removed on this iPhone" : "Removed elsewhere")
            let states = await harness.api.states
            XCTAssertEqual(states, removedHere ? [] : [.away])
        }
    }

    func testAManagerRemovingThisIPhoneOnTheAlarmScreenAsksForANewPairing() async throws {
        let manager = Capabilities(
            user: "owner", installation: [.presenceReport, .alarmView, .alarmControl, .systemManageUsers],
            ownBudget: .init(permissions: PresenceFixture.ownerPermissions, canView: true, canUseReceipts: true,
                             canManageDevices: true),
            householdAvailable: true
        )
        let alarm = AlarmDevicesAPIStub()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), capabilities: manager,
                                            alarmAPI: alarm)
        let app = harness.app
        let devices = try XCTUnwrap(app.makeAlarmStore()?.devices)
        XCTAssertNil(app.presenceOptInNotice)

        // Another device's enrollment: this iPhone still reports.
        await devices.confirmRemoval(AlarmDevicesAPIStub.device("other-token-id"))?.value
        XCTAssertNil(app.presence.withdrawal)
        XCTAssertNil(app.presenceOptInNotice)

        // Its own, while a report hestia accepted before the removal is still in flight.
        await harness.api.hold()
        app.presence.handle(.exited)
        try await waitUntil("report in flight") { await harness.api.isHeld }
        // The alarm screen closes and opens again before hestia answers.
        let own = AlarmDevicesAPIStub.device(PresenceFixture.credential.tokenID)
        await alarm.setUnenroll(.success(true))
        await alarm.holdUnenroll()
        let removal = try XCTUnwrap(devices.confirmRemoval(own))
        try await waitUntil("removal in flight") { await alarm.isUnenrollWaiting }
        app.closeAlarm()
        let reopened = try XCTUnwrap(app.makeAlarmStore())
        XCTAssertTrue(reopened.devices === devices)
        XCTAssertNil(reopened.devices?.confirmRemoval(own), "Still one removal at a time")
        app.closeAlarm()
        await alarm.releaseUnenroll()
        await removal.value
        XCTAssertTrue(devices.armedByRemoval, "Announced when the list opens again")
        XCTAssertTrue(app.presence.isWithdrawn(PresenceFixture.credential.tokenID, for: Self.account))
        XCTAssertNil(app.presence.unsentState)
        XCTAssertEqual(app.presenceOptInNotice?.key,
                       "Unpair this phone and pair it again so it can report presence.")
        XCTAssertFalse(app.offersRotatingDevicePair, "A rotation cannot add presence.report")
        await harness.api.release()
        try await waitUntil("the held report returned") { await !harness.api.isHeld }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(app.presence.withdrawal, "The earlier report's answer does not clear it")
        XCTAssertNil(app.presence.lastReported)
        XCTAssertTrue(app.presence.isEnabled, "The intent stays for the next pairing")
        let sent = await harness.api.states
        app.presence.handle(.entered)
        try await Task.sleep(for: .milliseconds(50))
        let after = await harness.api.states
        XCTAssertEqual(after, sent, "Nothing is reported for a removed enrollment")

        let relaunched = PresenceReporter(api: nil, location: FakePresenceLocation(), store: harness.store)
        XCTAssertEqual(relaunched.withdrawal, app.presence.withdrawal)
        let other = PresenceBinding(origin: PresenceFixture.origin, actor: "second")
        XCTAssertFalse(relaunched.isWithdrawn(PresenceFixture.credential.tokenID, for: other), "Another account")

        let target = try XCTUnwrap(app.receiptUnpairTarget())
        try await app.unpairReceipts(target)
        XCTAssertNotNil(app.presence.withdrawal)
        try await app.pairReceiptsByExchange()
        XCTAssertNil(app.presence.withdrawal, "A new enrollment replaced it")
        XCTAssertNil(harness.store.loadWithdrawal())
        XCTAssertNil(app.presenceOptInNotice)
    }

    func testForegroundTriesARefusedTokenAgain() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        await harness.api.fail(with: [.unauthorized])
        harness.app.presence.handle(.exited)
        try await waitUntil("refused") { harness.app.presence.reportingRefused }
        location.answer = .away
        harness.app.enterForeground()
        try await waitUntil("reported again") { await harness.api.states.count >= 2 }
        try await waitUntil("accepted") { !harness.app.presence.reportingRefused }
        harness.app.enterBackground()
    }

    func testForegroundDeliversPendingPlaceWhenCapabilitiesReturnUnauthorized() async throws {
        try await assertForegroundDeliversPendingPlace(capabilityError: .unauthorized, expectedPhase: .needsAuth)
    }

    func testForegroundDeliversPendingPlaceWhenCapabilitiesFailOffline() async throws {
        try await assertForegroundDeliversPendingPlace(capabilityError: .offline, expectedPhase: .ready)
    }

    private func assertForegroundDeliversPendingPlace(capabilityError: APIError, expectedPhase: AppState.Phase) async throws {
        let clock = FakeClock()
        let assertions = FakeBackgroundTasks()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), backgroundTasks: assertions,
                                            now: { clock.now })
        let app = harness.app
        XCTAssertEqual(app.phase, .ready)
        await harness.api.fail(with: [.retryable(delay: nil)])
        await harness.api.setOnCall { index in
            if index == 0 { clock.advance(by: .seconds(20)) }
        }
        app.presence.handle(.exited)
        try await waitUntil("background drain gave up on the pending place") { assertions.ended.count == 1 }
        XCTAssertEqual(app.presence.unsentState, .away)

        let checks = await harness.mock.count(.capabilities)
        await harness.mock.setCapabilitiesError(capabilityError)
        await harness.api.hold()
        app.enterForeground()
        defer { app.enterBackground() }
        try await waitUntil("foreground capability refresh attempted") { await harness.mock.count(.capabilities) > checks }
        try await waitUntil("phase after failed capability refresh") { app.phase == expectedPhase }
        try await waitUntil("pending report in flight on foreground entry") { await harness.api.isHeld }
        await harness.api.release()
        try await waitUntil("pending report accepted") { app.presence.lastReported == .away }
        let targets = await harness.api.targets
        XCTAssertEqual(targets, [PresenceFixture.target, PresenceFixture.target])
    }

    func testTheOptInCanBeTurnedOffAfterThisIPhoneWasRemoved() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        app.presence.recordWithdrawal(of: PresenceFixture.credential.tokenID, for: Self.account)
        XCTAssertTrue(app.showsPresenceSettings, "The toggle stays")
        XCTAssertNotNil(app.presenceOptInNotice)

        app.setPresenceEnabled(false)
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertFalse(harness.store.isEnabled)
        XCTAssertNil(app.presenceOptInNotice)
        try await waitUntil("rotated without presence") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == false
        }
        XCTAssertEqual(harness.tokens.load()?.issuedPermissions?.contains(Permission.budgetView.rawValue), true)
        let revoked = await harness.pairingAPI.revoked
        XCTAssertEqual(revoked, [], "Budget access stays")

        let before = await harness.pairingAPI.optIns
        app.setPresenceEnabled(true)
        XCTAssertNotNil(app.presenceOptInNotice, "Reporting still needs a fresh pairing")
        try await Task.sleep(for: .milliseconds(50))
        let after = await harness.pairingAPI.optIns
        XCTAssertEqual(after, before, "A removed iPhone does not join again by itself")
    }

    private static let account = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")

    func testARemovalConfirmedAfterTheSessionExpiredIsStillRecorded() async throws {
        let manager = Capabilities(
            user: "owner", installation: [.presenceReport, .alarmView, .alarmControl, .systemManageUsers],
            ownBudget: .init(permissions: PresenceFixture.ownerPermissions, canView: true, canUseReceipts: true,
                             canManageDevices: true),
            householdAvailable: true
        )
        let alarm = AlarmDevicesAPIStub()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), capabilities: manager,
                                            alarmAPI: alarm)
        let app = harness.app
        let devices = try XCTUnwrap(app.makeAlarmStore()?.devices)
        await alarm.holdUnenroll()
        let removal = try XCTUnwrap(devices.confirmRemoval(AlarmDevicesAPIStub.device(PresenceFixture.credential.tokenID)))
        try await waitUntil("removal in flight") { await alarm.isUnenrollWaiting }
        await alarm.setList(.failure(.unauthorized))
        await devices.load()
        XCTAssertEqual(app.phase, .needsAuth)
        XCTAssertNil(app.presence.withdrawal)
        await alarm.releaseUnenroll()
        await removal.value
        XCTAssertTrue(app.presence.isWithdrawn(PresenceFixture.credential.tokenID, for: Self.account))
        XCTAssertNotNil(harness.store.loadWithdrawal())
    }

    func testATokenInstalledForTheSameDeviceClearsARemovalOnlyWhenEnrolledAgain() {
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: MemoryPresenceHomeStore())
        reporter.recordWithdrawal(of: "test-phone", for: Self.account)
        reporter.tokenInstalled("test-phone", enrolledAgain: false)
        XCTAssertTrue(reporter.isWithdrawn("test-phone", for: Self.account))
        reporter.tokenInstalled("test-phone", enrolledAgain: true)
        XCTAssertNil(reporter.withdrawal)
    }

    func testPairWithTheIntentOffOmitsTheOptIn() async throws {
        let harness = try await makeHarness(token: nil, enabled: false)
        XCTAssertTrue(harness.app.showsPresenceSettings)
        let optIns = await harness.pairingAPI.optIns
        XCTAssertFalse(optIns.isEmpty, "The automatic fresh pair ran")
        XCTAssertFalse(optIns.contains(true), "A silent iPhone never joins the household quorum")
        XCTAssertEqual(harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue), false)
    }

    func testPairWithTheIntentOnIncludesTheOptIn() async throws {
        let harness = try await makeHarness(token: nil, enabled: true)
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns.first, true)
        XCTAssertEqual(priors.first, .some(nil))
        XCTAssertEqual(harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue), true)
    }

    func testTurningReportingOnReplacesATokenWithoutPresence() async throws {
        let narrow = PresenceFixture.token(presence: false)
        let harness = try await makeHarness(token: narrow, enabled: false)
        let app = harness.app
        XCTAssertNil(app.presenceOptInNotice)

        app.setPresenceEnabled(true)
        try await Task.sleep(for: .milliseconds(50))
        let early = await harness.pairingAPI.optIns
        XCTAssertEqual(early, [], "Not enrolled before the home point is set")
        XCTAssertNil(app.presenceOptInNotice)
        await app.setPresenceHome()
        try await waitUntil("the old token revoked") {
            await harness.pairingAPI.revokedTokens == [narrow.credential.token]
        }
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns, [true])
        XCTAssertEqual(priors, [nil], "A rotation cannot add presence.report")
        let installed = try XCTUnwrap(harness.tokens.load())
        XCTAssertEqual(installed.issuedPermissions?.contains(Permission.presenceReport.rawValue), true)
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertNil(app.presenceOptInNotice)

        app.presence.handle(.exited)
        try await waitUntil("report after pairing") { await harness.api.states.last == .away }
        let targets = await harness.api.targets
        XCTAssertEqual(targets.last?.credential, installed.credential)
    }

    func testTurningReportingOnKeepsTheTokenWhenHestiaRefusesANewOne() async throws {
        for (status, code) in [(409, "device_token_limit_reached"), (401, "native_session_required")] {
            let narrow = PresenceFixture.token(presence: false)
            let harness = try await makeHarness(token: narrow, enabled: false)
            let app = harness.app
            await harness.pairingAPI.failNext(with: .http(status: status, code: code))

            app.setPresenceEnabled(true)
            await app.setPresenceHome()
            try await waitUntil("refused") { await harness.pairingAPI.optIns == [true] }
            try await waitUntil("settled") { !app.receiptPairing.isBusy }
            XCTAssertNil(app.receiptPairing.deviceLimit, "A full device list must not block rotations")
            XCTAssertEqual(app.receiptPairing.requiresExchangeSignIn, status == 401)
            XCTAssertEqual(harness.tokens.load(), narrow)
            let revoked = await harness.pairingAPI.revoked
            XCTAssertEqual(revoked, [])
            XCTAssertNotNil(app.presenceOptInNotice)
        }
    }

    func testTurningReportingOnDuringAnExchangeWaitsForIt() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: false), enabled: false)
        let app = harness.app
        await harness.pairingAPI.hold()
        let rotation = Task { try await app.pairReceiptsByExchange() }
        try await waitUntil("rotation in flight") { await harness.pairingAPI.isHeld }
        app.setPresenceEnabled(true)
        await app.setPresenceHome()
        let during = await harness.pairingAPI.optIns
        XCTAssertEqual(during, [false])
        await harness.pairingAPI.release()
        _ = try await rotation.value
        try await waitUntil("paired again") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
        }
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [false, true])
    }

    func testAFreshPresenceTokenThatCannotBeInstalledIsRevoked() async throws {
        let narrow = PresenceFixture.token(presence: false)
        let harness = try await makeHarness(token: narrow, enabled: false)
        await harness.pairingAPI.hold()
        harness.app.setPresenceEnabled(true)
        await harness.app.setPresenceHome()
        try await waitUntil("in flight") { await harness.pairingAPI.isHeld }
        harness.app.saveAndConnect(PresenceFixture.origin.absoluteString)
        await harness.pairingAPI.release()
        try await waitUntil("revoked") { await harness.pairingAPI.revokedTokens == ["fresh-token-1"] }
        XCTAssertEqual(harness.tokens.load(), narrow)
    }

    func testAFreshPresenceTokenThatCannotBeSavedIsRevoked() async throws {
        let narrow = PresenceFixture.token(presence: false)
        let harness = try await makeHarness(token: narrow, enabled: false)
        await harness.pairingAPI.hold()
        harness.app.setPresenceEnabled(true)
        await harness.app.setPresenceHome()
        try await waitUntil("in flight") { await harness.pairingAPI.isHeld }
        harness.tokens.failNextSave()
        harness.tokens.failNextPendingSave()
        await harness.pairingAPI.release()
        try await waitUntil("revoked") { await harness.pairingAPI.revokedTokens == ["fresh-token-1"] }
        XCTAssertEqual(harness.tokens.load(), narrow)
    }

    func testAFreshTokenWithoutPresenceDoesNotReplaceTheOldOne() async throws {
        let narrow = PresenceFixture.token(presence: false)
        let harness = try await makeHarness(token: narrow, enabled: false, issuePresence: false)
        harness.app.setPresenceEnabled(true)
        await harness.app.setPresenceHome()
        try await waitUntil("revoked") { await harness.pairingAPI.revokedTokens == ["fresh-token-1"] }
        XCTAssertEqual(harness.tokens.load(), narrow)
    }

    func testTurningReportingOnWithAnEnrolledTokenExchangesNothing() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        harness.app.setPresenceEnabled(true)
        try await Task.sleep(for: .milliseconds(50))
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [])
    }

    func testToggleOffRotatesWithoutTheOptInSoHestiaUnenrolls() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        let before = await harness.pairingAPI.optIns
        XCTAssertEqual(before, [], "An enrolled token with the intent on is not rotated on refresh")

        harness.app.setPresenceEnabled(false)
        XCTAssertNil(harness.location.monitored)
        XCTAssertNil(harness.store.loadHome())
        XCTAssertNil(harness.app.presence.unsentState)
        try await waitUntil("unenrolling rotation") { await harness.pairingAPI.optIns.count == 1 }
        let optIns = await harness.pairingAPI.optIns
        let priors = await harness.pairingAPI.priors
        XCTAssertEqual(optIns, [false])
        XCTAssertEqual(priors, [enrolled.credential.token])
        try await waitUntil("grant dropped") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == false
        }
        harness.app.presence.handle(.exited)
        let calls = await harness.api.states
        XCTAssertEqual(calls, [])
    }

    func testSignOutDuringAFreshOptInPairRevokesTheLateToken() async throws {
        let harness = try await makeHarness(token: nil, enabled: true, connect: false)
        await harness.pairingAPI.hold()
        let connecting = Task { await harness.app.connect() }
        try await waitUntil("held fresh exchange") { await harness.pairingAPI.isHeld }

        let signedOut = await harness.app.signOut()
        XCTAssertTrue(signedOut)
        await harness.pairingAPI.release()
        await connecting.value

        try await waitUntil("late token revoked") { await harness.pairingAPI.revokedTokens.contains("fresh-token-1") }
        XCTAssertNil(harness.tokens.load())
    }

    func testSignOutDuringAnOptInRotationRevokesTheLateReplacement() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        await harness.pairingAPI.hold()
        let pairing = Task { try? await harness.app.pairReceiptsByExchange() }
        try await waitUntil("held rotation") { await harness.pairingAPI.isHeld }

        let signedOut = await harness.app.signOut()
        XCTAssertTrue(signedOut)
        await harness.pairingAPI.release()
        await pairing.value

        try await waitUntil("late replacement revoked") { await harness.pairingAPI.revokedTokens.contains("fresh-token-1") }
        XCTAssertNil(harness.tokens.load())
        XCTAssertEqual(harness.tokens.loadRotationJournal(), [])
    }

    func testOptOutDuringABusyExchangeUnenrollsOnceItSettles() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        await harness.pairingAPI.hold()
        let pairing = Task { try? await harness.app.pairReceiptsByExchange() }
        try await waitUntil("held opt-in rotation") { await harness.pairingAPI.isHeld }

        harness.app.setPresenceEnabled(false)
        await harness.pairingAPI.release()
        await pairing.value

        try await waitUntil("reconciling rotation") { await harness.pairingAPI.optIns == [true, false] }
        try await waitUntil("unenrolled") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == false
        }
    }

    func testLoginAsAnotherUserOnTheSameServerDropsTheOptInAndHome() async throws {
        let harness = try await makeHarness(token: nil, enabled: true)
        let app = harness.app
        XCTAssertTrue(app.presence.isEnabled)

        XCTAssertTrue(app.saveAndConnect(PresenceFixture.origin.absoluteString))
        XCTAssertTrue(app.presence.isEnabled, "A same-origin reconnect keeps the opt-in")
        await harness.mock.setCapabilities(Capabilities(user: "second", installation: [.presenceReport]))
        await app.login(user: "second", password: "fake-password")

        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertFalse(harness.store.isEnabled)
        XCTAssertNil(harness.store.loadHome())
        XCTAssertNil(harness.location.monitored)
    }

    func testExplicitSignOutRevokesTheEnrolledDeviceToken() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        let signedOut = await harness.app.signOut()
        XCTAssertTrue(signedOut)
        let revoked = await harness.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, [enrolled.credential.token], "Self-revocation unenrolls the device on hestia")
        XCTAssertNil(harness.tokens.load())
    }

    func testARevokeThatFailedAtSignOutIsRetriedWhileSignedOut() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        await harness.pairingAPI.failNextRevoke()
        let signedOut = await harness.app.signOut()
        XCTAssertTrue(signedOut)
        XCTAssertEqual(harness.tokens.pending.map(\.credential.token), [enrolled.credential.token])

        harness.app.enterForeground()
        try await waitUntil("revoked") { harness.tokens.pending.isEmpty }
        let revoked = await harness.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, [enrolled.credential.token, enrolled.credential.token])
        harness.app.enterBackground()
    }

    func testOptingOutWithoutBudgetAccessRevokesTheToken() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(
            token: enrolled, capabilities: Capabilities(user: "owner", installation: [.presenceReport])
        )
        XCTAssertNotNil(harness.tokens.load(), "Presence alone keeps the token while opted in")
        harness.app.setPresenceEnabled(false)
        try await waitUntil("revoked") { await harness.pairingAPI.revokedTokens == [enrolled.credential.token] }
        XCTAssertNil(harness.tokens.load())
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [])
    }

    func testAfterUnpairOnlyPairingByHandEnrollsAgain() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        // Opening the app again may pair for receipts, never for presence.
        app.enterBackground()
        app.enterForeground()
        await app.connect()
        try await Task.sleep(for: .milliseconds(50))
        let automatic = await harness.pairingAPI.optIns
        XCTAssertFalse(automatic.contains(true))
        XCTAssertNil(harness.location.monitored)
        app.enterBackground()

        // A token paired without presence leaves by Unpair first; then Pair enrolls.
        if let target = try app.receiptUnpairTarget() { try await app.unpairReceipts(target) }
        try await app.pairReceiptsByExchange()
        let byHand = await harness.pairingAPI.optIns
        XCTAssertEqual(byHand.last, true)
        XCTAssertEqual(harness.location.monitored?.home, PresenceFixture.home)
    }

    func testAnEnrollmentWhoseCleanupFailsIsStillWatched() async throws {
        // After Unpair, Vesta paired for receipts by itself.
        let harness = try await makeHarness(token: PresenceFixture.token(presence: false))
        harness.store.update { $0.isUnpaired = true }
        harness.app.presence.settleUnpaired()
        XCTAssertNil(harness.location.monitored)

        harness.tokens.failNextPendingSave()
        await harness.app.setPresenceHome()
        try await waitUntil("enrolled and watching") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
                && harness.location.monitored != nil
        }
        XCTAssertFalse(harness.app.presence.isUnpaired)
    }

    func testUnpairDropsAnEnrollmentRequestAndALateHomeFix() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), location: location)
        let app = harness.app
        harness.store.update { $0.enrollmentPending = true }
        location.holdFix = true
        let setting = Task { await app.setPresenceHome() }
        try await waitUntil("waiting for a fix") { location.heldFix != nil }
        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        XCTAssertNil(harness.store.record.enrollmentPending)
        location.releaseFix()
        await setting.value
        XCTAssertNil(harness.store.record.enrollmentPending, "A late fix asks for nothing")
        try await Task.sleep(for: .milliseconds(50))
        let optIns = await harness.pairingAPI.optIns
        XCTAssertFalse(optIns.contains(true))
    }

    func testAnUnpairThatFailsKeepsReporting() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        let target = try XCTUnwrap(harness.app.receiptUnpairTarget())
        harness.tokens.failNextPendingSave()
        do {
            try await harness.app.unpairReceipts(target)
            XCTFail("The unpair could not be stored")
        } catch {}
        XCTAssertEqual(harness.tokens.load(), enrolled)
        XCTAssertEqual(harness.location.monitored?.home, PresenceFixture.home)
        harness.app.presence.handle(.exited)
        try await waitUntil("still reporting") { await harness.api.states.contains(.away) }
    }

    func testRotationCleanupFailureDoesNotMakeTheReplacementWaitForTheOldRetryAfter() async throws {
        let clock = FakeClock()
        let assertions = FakeBackgroundTasks()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true),
                                            backgroundTasks: assertions, now: { clock.now })
        let app = harness.app
        await harness.api.fail(with: [.retryable(delay: 300)])
        app.presence.handle(.entered)
        try await waitUntil("old bearer ended its drain with a long server pause") { assertions.ended.count == 1 }
        XCTAssertEqual(app.presence.unsentState, .home)

        harness.tokens.failNextRotationJournalSave { $0.isEmpty }
        do {
            try await app.pairReceiptsByExchange()
            XCTFail("Expected journal cleanup to fail")
        } catch DevicePairingError.storage {}

        let replacement = try XCTUnwrap(harness.tokens.load())
        XCTAssertEqual(replacement.credential.tokenID, PresenceFixture.credential.tokenID)
        XCTAssertNotEqual(replacement.credential.token, PresenceFixture.credential.token)
        XCTAssertEqual(harness.tokens.loadRotationJournal().map(\.state), [.replaced])
        XCTAssertEqual(harness.tokens.loadRotationJournal().first?.replacement, replacement)
        try await waitUntil("replacement reported home with the clock still at the original time") {
            app.presence.lastReported == .home
        }
        let targets = await harness.api.targets
        XCTAssertEqual(targets.map(\.credential), [PresenceFixture.credential, replacement.credential])
    }

    func testRotationCleanupFailureReconcilesAReplacementForARefusedBearer() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.api.fail(with: [.unauthorized])
        app.presence.handle(.exited)
        try await waitUntil("old bearer refused") { app.presence.reportingRefused }
        app.presence.handle(.entered)
        XCTAssertEqual(app.presence.unsentState, .home)

        await harness.api.hold()
        harness.tokens.failNextRotationJournalSave { $0.isEmpty }
        do {
            try await app.pairReceiptsByExchange()
            XCTFail("Expected journal cleanup to fail")
        } catch DevicePairingError.storage {}

        XCTAssertFalse(app.presence.reportingRefused, "Installation clears the old refusal before a new response")
        XCTAssertEqual(harness.tokens.loadRotationJournal().map(\.state), [.replaced])
        try await waitUntil("replacement report in flight") { await harness.api.isHeld }
        await harness.api.release()
        try await waitUntil("home accepted") { app.presence.lastReported == .home }
    }

    func testRotationCleanupReplayKeepsTheInstalledReplacementRefusal() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        harness.tokens.failNextRotationJournalSave { $0.isEmpty }
        do {
            try await app.pairReceiptsByExchange()
            XCTFail("Expected journal cleanup to fail")
        } catch DevicePairingError.storage {}
        let replacement = try XCTUnwrap(harness.tokens.loadRotationJournal().first?.replacement)
        XCTAssertEqual(harness.tokens.load(), replacement)

        await harness.api.fail(with: [.unauthorized])
        app.presence.handle(.exited)
        try await waitUntil("replacement bearer refused") { app.presence.reportingRefused }
        app.presence.handle(.entered)
        XCTAssertEqual(app.presence.unsentState, .home)

        harness.tokens.failNextRotationJournalSave { $0.isEmpty }
        do {
            try await app.pairReceiptsByExchange()
            XCTFail("Expected replayed journal cleanup to fail")
        } catch DevicePairingError.storage {}
        XCTAssertTrue(app.presence.reportingRefused, "Exchange replay did not install another bearer")
        app.receiptPairing.refreshStatus()
        XCTAssertTrue(harness.tokens.loadRotationJournal().isEmpty)
        XCTAssertEqual(harness.tokens.load(), replacement)
        XCTAssertTrue(app.presence.reportingRefused, "Status refresh kept the replacement's refusal")
        XCTAssertEqual(app.presence.unsentState, .home)
    }

    func testStatusRefreshPromotesAnUnsavedReplacementAndClearsTheOldRefusal() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        let app = harness.app
        await harness.api.fail(with: [.unauthorized])
        app.presence.handle(.exited)
        try await waitUntil("old bearer refused") { app.presence.reportingRefused }
        app.presence.handle(.entered)

        harness.tokens.failNextSave()
        do {
            try await app.pairReceiptsByExchange()
            XCTFail("Expected replacement save to fail")
        } catch DevicePairingError.storage {}
        XCTAssertEqual(harness.tokens.load(), enrolled)
        XCTAssertTrue(app.presence.reportingRefused)
        let replacement = try XCTUnwrap(harness.tokens.loadRotationJournal().first?.replacement)

        await harness.api.hold()
        app.receiptPairing.refreshStatus()
        XCTAssertEqual(harness.tokens.load(), replacement)
        XCTAssertTrue(harness.tokens.loadRotationJournal().isEmpty)
        XCTAssertFalse(app.presence.reportingRefused, "Recovery clears the refusal before the report returns")
        try await waitUntil("recovered bearer report in flight") { await harness.api.isHeld }
        await harness.api.release()
        try await waitUntil("recovered bearer delivered home") { app.presence.lastReported == .home }
        let targets = await harness.api.targets
        XCTAssertEqual(targets.map(\.credential), [enrolled.credential, replacement.credential])
    }

    private enum PresenceStop: CaseIterable {
        case disable, withdrawal, unpair, signOut, replaceAccount

        @MainActor
        func apply(to harness: Harness) async throws {
            let app = harness.app
            switch self {
            case .disable:
                app.presence.setEnabled(false)
            case .withdrawal:
                app.presence.recordWithdrawal(of: PresenceFixture.credential.tokenID, for: AlarmPresenceAppTests.account)
            case .unpair:
                try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
            case .signOut:
                let signedOut = await app.signOut()
                XCTAssertTrue(signedOut)
            case .replaceAccount:
                await harness.mock.setCapabilities(Capabilities(user: "second", installation: [.presenceReport]))
                await app.login(user: "second", password: "fake-password")
                XCTAssertFalse(app.presence.isEnabled)
            }
        }
    }

    func testStoppingDuringEitherPauseEndsTheAssertionBeforeItsStaleExpiration() async throws {
        for action in PresenceStop.allCases {
            for serverDelay in [nil, 7] as [TimeInterval?] {
                let gate = SleepGate()
                let assertions = FakeBackgroundTasks()
                let clock = FakeClock()
                let harness = try await makeHarness(token: PresenceFixture.token(presence: true),
                                                    backgroundTasks: assertions, sleep: { duration in
                    try await gate.sleep(duration)
                    clock.advance(by: duration)
                }, now: { clock.now })
                await harness.api.fail(with: [.retryable(delay: serverDelay)])
                harness.app.presence.handle(.entered)
                try await waitUntil("report waiting in a retry pause before \(action)") { await gate.pending == 1 }
                let staleExpiration = try XCTUnwrap(assertions.expire)
                XCTAssertTrue(assertions.ended.isEmpty)

                try await action.apply(to: harness)
                XCTAssertEqual(assertions.began.count, 1)
                XCTAssertEqual(assertions.ended, assertions.began, "\(action) ended the assertion")
                staleExpiration()
                XCTAssertEqual(assertions.ended, assertions.began, "The stale expiration did nothing")
                try await waitUntil("stopped pause cancelled") { await gate.pending == 0 }
                XCTAssertNil(harness.app.presence.unsentState)
                XCTAssertNil(harness.app.presence.lastReported)
                let calls = await harness.api.states
                XCTAssertEqual(calls, [.home])
            }
        }
    }

    func testWithdrawalUnpairSignOutAndAccountSwitchCancelTheForegroundRetryTimer() async throws {
        for action in [PresenceStop.withdrawal, .unpair, .signOut, .replaceAccount] {
            let clock = FakeClock()
            let gate = SleepGate()
            let harness = try await makeHarness(token: PresenceFixture.token(presence: true),
                                                sleep: { try await gate.sleep($0) }, now: { clock.now })
            await harness.api.fail(with: [.retryable(delay: 300)])
            harness.app.presence.enterForeground()
            harness.app.presence.handle(.entered)
            try await waitUntil("foreground timer is waiting before \(action)") { await gate.pending == 1 }

            try await action.apply(to: harness)
            try await waitUntil("\(action) cancelled the foreground timer") { await gate.pending == 0 }
            XCTAssertNil(harness.app.presence.unsentState)
            let calls = await harness.api.states
            let waits = await gate.waits
            XCTAssertEqual(calls, [.home])
            XCTAssertEqual(waits, [.seconds(300)])
        }
    }

    func testUnpairFinishesARotationThatCouldNotCleanUp() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        // The new token is installed, but its journal entry stays.
        harness.tokens.failNextRotationJournalSave { $0.isEmpty }
        do {
            _ = try await app.pairReceiptsByExchange()
            XCTFail("The cleanup could not be stored")
        } catch {}
        XCTAssertEqual(harness.tokens.loadRotationJournal().map(\.state), [.replaced])
        let target = try XCTUnwrap(app.receiptUnpairTarget())

        harness.tokens.failNextRotationJournalSave { $0.isEmpty }
        do {
            try await app.unpairReceipts(target)
            XCTFail("An unpair that kept the token is not a success")
        } catch {}
        XCTAssertEqual(harness.tokens.load(), target.token)
        XCTAssertFalse(app.presence.isUnpaired)

        try await app.unpairReceipts(target)
        XCTAssertNil(harness.tokens.load())
        XCTAssertTrue(app.presence.isUnpaired)
        XCTAssertNil(harness.location.monitored)
    }

    func testUnpairDropsARotationThatWasNeverSent() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        harness.tokens.failNextRotationJournalSave { $0.contains { $0.state == .sent } }
        do {
            _ = try await harness.app.pairReceiptsByExchange()
            XCTFail("The rotation could not be recorded as sent")
        } catch {}
        XCTAssertEqual(harness.tokens.loadRotationJournal().map(\.state), [.intent])
        XCTAssertEqual(harness.tokens.load(), enrolled)

        try await harness.app.unpairReceipts(XCTUnwrap(harness.app.receiptUnpairTarget()))
        XCTAssertNil(harness.tokens.load())
        XCTAssertTrue(harness.tokens.loadRotationJournal().isEmpty)
        XCTAssertTrue(harness.app.presence.isUnpaired)
        XCTAssertNil(harness.location.monitored)
    }

    func testAnUnpairDuringARotationIsNotReportedAsDone() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        let app = harness.app
        let target = try XCTUnwrap(app.receiptUnpairTarget())
        await harness.pairingAPI.hold()
        await harness.pairingAPI.failNext(with: .http(status: 503, code: nil))
        let rotation = Task { try await app.pairReceiptsByExchange() }
        try await waitUntil("rotation in flight") { await harness.pairingAPI.isHeld }
        do {
            try await app.unpairReceipts(target)
            XCTFail("The rotation still holds the token")
        } catch {}
        XCTAssertEqual(harness.tokens.load(), enrolled)
        await harness.pairingAPI.release()
        _ = try? await rotation.value
    }

    func testAnUnpairAfterARotationWithAnUnknownOutcomeIsNotReportedAsDone() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.pairingAPI.failNext(with: .http(status: 503, code: nil))
        _ = try? await app.pairReceiptsByExchange()
        XCTAssertEqual(harness.tokens.loadRotationJournal().map(\.state), [.outcomeUnknown])
        let target = try XCTUnwrap(app.receiptUnpairTarget())
        do {
            try await app.unpairReceipts(target)
            XCTFail("Recovery can still bring the pairing back")
        } catch {}
        XCTAssertEqual(harness.tokens.load(), target.token)

        // The recovery settles the rotation; then the same request goes through.
        _ = try await app.pairReceiptsByExchange()
        try await app.unpairReceipts(XCTUnwrap(app.receiptUnpairTarget()))
        XCTAssertNil(harness.tokens.load())
        XCTAssertTrue(app.presence.isUnpaired)
    }

    func testAnOptOutDuringARefusedRotationIsNotSentAgain() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        await harness.pairingAPI.hold()
        await harness.pairingAPI.failNext(with: .http(status: 409, code: "device_token_prior_invalid"))
        let rotation = Task { try await app.pairReceiptsByExchange() }
        try await waitUntil("rotation in flight") { await harness.pairingAPI.isHeld }
        app.setPresenceEnabled(false)
        await harness.pairingAPI.release()
        _ = try await rotation.value
        let optIns = await harness.pairingAPI.optIns
        XCTAssertEqual(optIns, [true, false])
    }

    func testLosingAlwaysBeforeAQueuedEnrollmentKeepsTheRequest() async throws {
        let location = FakePresenceLocation()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: false), enabled: false, location: location)
        harness.app.setPresenceEnabled(true)
        await harness.app.setPresenceHome()
        // The queued enrollment runs after Always is gone.
        location.authorization = .whenInUse
        harness.app.presence.handle(.authorizationChanged(.whenInUse))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(harness.app.presence.isEnrollmentPending)

        location.authorization = .always
        harness.app.presence.handle(.authorizationChanged(.always))
        try await waitUntil("enrolled once Always is back") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
        }
    }

    func testARequestToEnrollOutlivesARelaunch() async throws {
        let narrow = PresenceFixture.token(presence: false)
        let requested = try await makeHarness(token: narrow, enrollmentPending: true)
        try await waitUntil("enrolled after the relaunch") {
            requested.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
        }
        XCTAssertFalse(requested.app.presence.isEnrollmentPending)

        // Without the user's request, a launch never takes reporting back.
        let untouched = try await makeHarness(token: narrow)
        try await Task.sleep(for: .milliseconds(50))
        let optIns = await untouched.pairingAPI.optIns
        XCTAssertEqual(optIns, [])
    }

    func testAlwaysGrantedLaterFinishesTheOptIn() async throws {
        let location = FakePresenceLocation(authorization: .whenInUse)
        let harness = try await makeHarness(token: PresenceFixture.token(presence: false), enabled: false, location: location)
        harness.app.setPresenceEnabled(true)
        await harness.app.setPresenceHome()
        try await Task.sleep(for: .milliseconds(50))
        let early = await harness.pairingAPI.optIns
        XCTAssertEqual(early, [])
        XCTAssertNil(harness.app.presenceOptInNotice)

        harness.app.presence.handle(.authorizationChanged(.always))
        try await waitUntil("enrolled") {
            harness.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
        }
    }

    func testServerAddressChangeRevokesTheEnrolledDeviceToken() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        XCTAssertTrue(harness.app.saveAndConnect(PresenceFixture.otherOrigin.absoluteString))
        try await waitUntil("device token revoked") { await harness.pairingAPI.revokedTokens == [enrolled.credential.token] }
        XCTAssertFalse(harness.app.presence.isEnabled)
        XCTAssertNil(harness.store.loadHome())
    }

    func testSessionExpiryIsNotALogoutAndReportingContinues() async throws {
        let enrolled = PresenceFixture.token(presence: true)
        let harness = try await makeHarness(token: enrolled)
        let app = harness.app
        await harness.mock.setCapabilitiesError(.unauthorized)
        await app.refresh()
        XCTAssertEqual(app.phase, .needsAuth)

        XCTAssertTrue(app.presence.isEnabled, "The intent survives a session 401")
        XCTAssertTrue(app.presence.hasHome)
        XCTAssertEqual(harness.tokens.load(), enrolled, "The device token survives a session 401")
        let revoked = await harness.pairingAPI.revokedTokens
        XCTAssertEqual(revoked, [])

        app.presence.handle(.exited)
        try await waitUntil("reported on the still-valid device token") { await harness.api.states == [.away] }
        let targets = await harness.api.targets
        XCTAssertEqual(targets, [PresenceFixture.target])

        // An explicit sign-out afterwards still ends reporting and revokes the token.
        let signedOut = await app.signOut()
        XCTAssertTrue(signedOut)
        app.presence.handle(.entered)
        let calls = await harness.api.states
        XCTAssertEqual(calls, [.away])
        try await waitUntil("revoked on sign-out") { await harness.pairingAPI.revokedTokens == [enrolled.credential.token] }
    }

    func testForegroundingWithAnExpiredSessionStillTakesASample() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        await harness.mock.setCapabilitiesError(.unauthorized)
        await harness.app.refresh()
        XCTAssertEqual(harness.app.phase, .needsAuth)
        harness.location.answer = .away
        harness.app.enterForeground()
        try await waitUntil("sampled") { await harness.api.states == [.away] }
        harness.app.enterBackground()
    }

    func testRotationKeepsTheOptInOnlyWithTheIntentOnAndAnEnrolledToken() async throws {
        let enrolled = try await makeHarness(token: PresenceFixture.token(presence: true))
        try await enrolled.app.pairReceiptsByExchange()
        let kept = await enrolled.pairingAPI.optIns
        let keptPriors = await enrolled.pairingAPI.priors
        XCTAssertEqual(kept, [true])
        XCTAssertEqual(keptPriors, [PresenceFixture.credential.token])
        XCTAssertEqual(enrolled.tokens.load()?.issuedPermissions?.contains(Permission.presenceReport.rawValue), true)

        // A rotation cannot add presence.report, so a narrow token rotates without the key.
        let narrow = try await makeHarness(token: PresenceFixture.token(presence: false))
        try await narrow.app.pairReceiptsByExchange()
        let omitted = await narrow.pairingAPI.optIns
        XCTAssertEqual(omitted, [false])
    }

    func testAccountWithoutPresenceNeverRequestsItOnPairing() async throws {
        let harness = try await makeHarness(token: nil, capabilities: PresenceFixture.capabilities(presence: false),
                                            enabled: false)
        XCTAssertFalse(harness.app.showsPresenceSettings)
        try await harness.app.pairReceiptsByExchange()
        let optIns = await harness.pairingAPI.optIns
        XCTAssertFalse(optIns.isEmpty)
        XCTAssertFalse(optIns.contains(true))
    }

    func testColdStartThenLogoutStopsARegionThisProcessDidNotRegister() async throws {
        // A fresh process: opted in, but the home point is unreadable, so nothing in memory says
        // monitoring is active, while iOS still monitors the region from an earlier process.
        let location = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let scheduler = FakeScheduler()
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true), withHome: false,
                                            location: location, scheduler: scheduler)
        XCTAssertFalse(harness.app.presence.hasHome)
        XCTAssertNotNil(location.monitored)

        let signedOut = await harness.app.signOut()
        XCTAssertTrue(signedOut)
        XCTAssertNil(location.monitored)
        XCTAssertGreaterThanOrEqual(location.stopCount, 1)
        XCTAssertGreaterThanOrEqual(scheduler.cancelled, 1)
        XCTAssertFalse(harness.store.isEnabled)
        XCTAssertNil(harness.app.presence.unsentState)
    }

    func testLogoutStopsMonitoringDeletesHomeAndClearsTheOptIn() async throws {
        let harness = try await makeHarness(token: PresenceFixture.token(presence: true))
        let app = harness.app
        XCTAssertNotNil(harness.location.monitored)

        let signedOut = await app.signOut()
        XCTAssertTrue(signedOut)
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertFalse(harness.store.isEnabled)
        XCTAssertNil(harness.store.loadHome())
        XCTAssertNil(harness.location.monitored)
        XCTAssertFalse(app.showsPresenceSettings)
        app.presence.handle(.exited)
        let calls = await harness.api.states
        XCTAssertEqual(calls, [])
    }
}

// MARK: - System adapters

@MainActor
final class PresenceSystemAdapterTests: XCTestCase {
    func testKeychainStoreKeepsHomeOnTheDeviceAndClearsIt() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.store.\(UUID())"))
        let store = KeychainPresenceHomeStore(defaults: defaults)
        store.clearHome()
        store.isEnabled = false
        defer {
            store.clearHome()
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: KeychainPresenceHomeStore.service,
                           kSecAttrAccount as String: KeychainPresenceHomeStore.stateAccount] as CFDictionary)
        }
        XCTAssertTrue(store.isAvailable)
        XCTAssertFalse(store.isEnabled)
        store.isEnabled = true
        XCTAssertTrue(store.isEnabled)
        let reread = KeychainPresenceHomeStore(defaults: defaults)
        XCTAssertTrue(reread.isEnabled, "The opt-in survives a relaunch in the Keychain")
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("vesta.presence") },
                      "Nothing about presence goes to UserDefaults")
        store.isEnabled = false

        XCTAssertNil(store.loadHome())
        try store.saveHome(PresenceFixture.home)
        XCTAssertEqual(store.loadHome(), PresenceFixture.home)
        try store.saveHome(HomeLocation(latitude: 1, longitude: 2))
        XCTAssertEqual(store.loadHome(), HomeLocation(latitude: 1, longitude: 2))
        store.clearHome()
        XCTAssertNil(store.loadHome())
        XCTAssertNil(defaults.object(forKey: "vesta.presence.home"), "Coordinates never go to UserDefaults")
    }

    func testARegionIOSWasStillRegisteringIsStoppedToo() throws {
        let manager = SlowRegionManager()
        let provider = CoreLocationPresenceProvider(manager: manager)
        provider.startMonitoring(home: PresenceFixture.home, radius: 150)
        let pending = try XCTUnwrap(manager.requested.first)
        XCTAssertTrue(manager.monitoredRegions.isEmpty)
        provider.stopMonitoring()
        XCTAssertEqual(manager.stopped, [pending.identifier])

        // iOS registers it after all.
        manager.registered = [pending]
        provider.locationManager(manager, didStartMonitoringFor: pending)
        XCTAssertEqual(manager.stopped, [pending.identifier, pending.identifier])
        XCTAssertNil(provider.monitoredHome)
    }

    func testCoreLocationProviderForwardsOnlyTheHomeRegionsEvents() throws {
        let provider = CoreLocationPresenceProvider()
        var events: [PresenceLocationEvent] = []
        provider.onEvent = { events.append($0) }
        let manager = CLLocationManager()
        provider.startMonitoring(home: PresenceFixture.home, radius: 150)
        defer { provider.stopMonitoring() }
        let current = try XCTUnwrap(provider.currentIdentifier)
        XCTAssertTrue(current.hasPrefix(CoreLocationPresenceProvider.regionPrefix))
        let home = CLCircularRegion(center: .init(latitude: 10, longitude: 20), radius: 150, identifier: current)
        let other = CLCircularRegion(center: .init(latitude: 10, longitude: 20), radius: 150, identifier: "other")

        provider.locationManager(manager, didEnterRegion: home)
        provider.locationManager(manager, didExitRegion: home)
        provider.locationManager(manager, didDetermineState: .outside, for: home)
        provider.locationManager(manager, monitoringDidFailFor: home, withError: URLError(.unknown))
        provider.locationManager(manager, didEnterRegion: other)
        provider.locationManager(manager, didExitRegion: other)
        provider.locationManager(manager, didDetermineState: .inside, for: other)
        provider.locationManager(manager, monitoringDidFailFor: other, withError: URLError(.unknown))
        provider.locationManagerDidChangeAuthorization(manager)
        // No pending fix: a late answer or failure is ignored.
        provider.locationManager(manager, didUpdateLocations: [CLLocation(latitude: 1, longitude: 2)])
        provider.locationManager(manager, didFailWithError: URLError(.unknown))

        XCTAssertEqual(Array(events.prefix(4)), [.entered, .exited, .determined(.away), .monitoringFailed])
        XCTAssertEqual(events.count, 5)
        if case .authorizationChanged = events.last {} else { XCTFail("Authorization change not forwarded") }
        XCTAssertEqual(provider.authorization, CoreLocationPresenceProvider.map(manager.authorizationStatus))
    }

    func testANewHomeGetsANewIdentifierAndIgnoresTheOldRegionsLateCallbacks() throws {
        let provider = CoreLocationPresenceProvider()
        defer { provider.stopMonitoring() }
        var events: [PresenceLocationEvent] = []
        provider.onEvent = { events.append($0) }
        let manager = CLLocationManager()

        provider.startMonitoring(home: PresenceFixture.home, radius: 150)
        let old = try XCTUnwrap(provider.currentIdentifier)
        provider.startMonitoring(home: HomeLocation(latitude: 11, longitude: 21), radius: 150)
        let new = try XCTUnwrap(provider.currentIdentifier)
        XCTAssertNotEqual(old, new)

        // State is asked only after iOS confirms the new registration.
        provider.requestState()
        XCTAssertTrue(provider.hasDeferredStateRequest)
        let oldRegion = CLCircularRegion(center: .init(latitude: 10, longitude: 20), radius: 150, identifier: old)
        provider.locationManager(manager, didStartMonitoringFor: oldRegion)
        XCTAssertTrue(provider.hasDeferredStateRequest, "The old region's confirmation does not count")
        provider.locationManager(manager, didExitRegion: oldRegion)
        provider.locationManager(manager, didDetermineState: .outside, for: oldRegion)
        XCTAssertEqual(events, [], "A late callback for the previous home is ignored")

        let newRegion = CLCircularRegion(center: .init(latitude: 11, longitude: 21), radius: 150, identifier: new)
        provider.locationManager(manager, didStartMonitoringFor: newRegion)
        XCTAssertFalse(provider.hasDeferredStateRequest)
        provider.locationManager(manager, didDetermineState: .inside, for: newRegion)
        XCTAssertEqual(events, [.determined(.home)])
    }

    func testCoreLocationProviderStopsEveryRegionAndSchedulerIsSafeToCall() {
        let provider = CoreLocationPresenceProvider()
        provider.startMonitoring(home: PresenceFixture.home, radius: 150)
        provider.requestState()
        _ = provider.monitoredHome  // CoreLocation updates monitoredRegions asynchronously.
        provider.stopMonitoring()
        provider.requestState()

        BackgroundPresenceRefreshScheduler.shared.schedule()
        BackgroundPresenceRefreshScheduler.shared.cancel()
        XCTAssertEqual(BackgroundPresenceRefreshScheduler.identifier, "ie.klatt.vesta.presence-refresh")
    }

    /// iOS ends an app that submits a request without a registered launch handler.
    func testNoRefreshIsSubmittedWithoutARegisteredHandler() {
        var submitted: [String] = []
        var registrations = 0
        var accepts = false
        let scheduler = BackgroundPresenceRefreshScheduler(
            registerHandler: { _ in registrations += 1; return accepts },
            submit: { submitted.append($0.identifier) }
        )
        scheduler.schedule()
        scheduler.register()
        scheduler.schedule()
        XCTAssertEqual(submitted, [], "Not registered, or refused")
        accepts = true
        scheduler.register()
        scheduler.register()
        XCTAssertEqual(registrations, 2)
        scheduler.schedule()
        XCTAssertEqual(submitted, [BackgroundPresenceRefreshScheduler.identifier])
    }

    func testPendingPlaceRequestsAnEarlierRefresh() throws {
        var dates: [Date] = []
        let scheduler = BackgroundPresenceRefreshScheduler(registerHandler: { _ in true },
                                                            submit: { if let date = $0.earliestBeginDate { dates.append(date) } })
        scheduler.register()
        let now = Date()
        scheduler.schedule()
        scheduler.schedule(retryInterval: 5 * 60)
        scheduler.schedule(retryInterval: 15 * 60)
        scheduler.schedule(retryInterval: 60 * 60)
        XCTAssertEqual(dates.count, 4)
        XCTAssertEqual(dates[0].timeIntervalSince(now), 6 * 60 * 60, accuracy: 1)
        XCTAssertEqual(dates[1].timeIntervalSince(now), 5 * 60, accuracy: 1)
        XCTAssertEqual(dates[2].timeIntervalSince(now), 15 * 60, accuracy: 1)
        XCTAssertEqual(dates[3].timeIntervalSince(now), 60 * 60, accuracy: 1)
    }

    func testABackgroundTaskRunsTheRefreshAndCompletesAlsoWhenItExpires() async throws {
        var handler: BackgroundPresenceRefreshScheduler.Handler?
        let scheduler = BackgroundPresenceRefreshScheduler(registerHandler: { handler = $0; return true }, submit: { _ in })
        scheduler.register()
        let run = try XCTUnwrap(handler)
        var refreshes = 0
        scheduler.onRefresh = { refreshes += 1; return true }
        let finished = FakeRefreshTask()
        run(finished)
        try await waitUntil("completed") { finished.completions == [true] }
        XCTAssertEqual(refreshes, 1)

        var releaseRefresh: CheckedContinuation<Void, Never>?
        scheduler.onRefresh = {
            await withCheckedContinuation { releaseRefresh = $0 }
            refreshes += 1
            return true
        }
        let expired = FakeRefreshTask()
        run(expired)
        try await waitUntil("refresh held with no report") { releaseRefresh != nil }
        try await expired.expireFromBackground()
        try await waitUntil("expired") { expired.completions == [false] }
        releaseRefresh?.resume()
        releaseRefresh = nil
        try await waitUntil("held refresh returned") { refreshes == 2 }
        XCTAssertEqual(expired.completions, [false])
    }

    func testExpiredRefreshLeavesSuccessfulReportRunning() async throws {
        try await assertExpiredRefreshLeavesReportRunning(failures: [])
    }

    func testExpiredRefreshLeavesFailedReportPending() async throws {
        try await assertExpiredRefreshLeavesReportRunning(
            failures: Array(repeating: .retryable(delay: nil), count: PresenceReporter.maxReportRetryAttempts + 1)
        )
    }

    private func assertExpiredRefreshLeavesReportRunning(failures: [PresenceReportFailure]) async throws {
        var handler: BackgroundPresenceRefreshScheduler.Handler?
        let scheduler = BackgroundPresenceRefreshScheduler(registerHandler: { handler = $0; return true }, submit: { _ in })
        scheduler.register()
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(PresenceFixture.home)
        let location = FakePresenceLocation()
        location.answer = .home
        let api = PresenceAPIRecorder()
        await api.fail(with: failures)
        await api.hold()
        let assertions = FakeBackgroundTasks()
        let polls = SleepGate()
        let reporter = PresenceReporter(api: api, location: location, store: store, scheduler: scheduler,
                                        backgroundTasks: assertions, sleep: { duration in
            try await polls.holdFirst(duration)
        })
        reporter.target = { PresenceFixture.target }
        reporter.isAllowed = { true }
        var refreshReturned = false
        scheduler.onRefresh = {
            let success = await reporter.backgroundRefresh()
            refreshReturned = true
            return success
        }
        let task = FakeRefreshTask()
        let run = try XCTUnwrap(handler)
        run(task)
        try await waitUntil("held refresh poll") { await polls.pending == 1 }
        try await waitUntil("held report") { await api.isHeld }

        try await task.expireFromBackground()
        try await waitUntil("expired refresh completes without its poll") { task.completions == [false] }
        try await waitUntil("refresh returned after expiration") { refreshReturned }
        XCTAssertEqual(reporter.unsentState, .home)
        XCTAssertEqual(assertions.began.count, 1)
        XCTAssertTrue(assertions.ended.isEmpty)

        await api.release()
        try await waitUntil("report drain ended") { assertions.ended == assertions.began }
        let cancelled = await api.cancelledCalls
        XCTAssertEqual(cancelled, 0)
        XCTAssertEqual(reporter.lastReported, failures.isEmpty ? .home : nil)
        XCTAssertEqual(reporter.unsentState, failures.isEmpty ? nil : .home)
        XCTAssertEqual(task.completions, [false])
    }

    func testRefreshPollBoundCompletesUnsuccessfullyWithAReportPending() async throws {
        var handler: BackgroundPresenceRefreshScheduler.Handler?
        let scheduler = BackgroundPresenceRefreshScheduler(registerHandler: { handler = $0; return true }, submit: { _ in })
        scheduler.register()
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(PresenceFixture.home)
        let location = FakePresenceLocation()
        location.answer = .home
        let api = PresenceAPIRecorder()
        await api.hold()
        let reporter = PresenceReporter(api: api, location: location, store: store, scheduler: scheduler,
                                        backgroundTasks: FakeBackgroundTasks(),
                                        sleep: { _ in try Task.checkCancellation() })
        reporter.target = { PresenceFixture.target }
        reporter.isAllowed = { true }
        scheduler.onRefresh = { await reporter.backgroundRefresh() }

        let task = FakeRefreshTask()
        let run = try XCTUnwrap(handler)
        run(task)
        try await waitUntil("refresh reaches its poll bound") { task.completions == [false] }
        try await waitUntil("report held") { await api.isHeld }
        XCTAssertEqual(reporter.unsentState, .home)
        await api.release()
        try await waitUntil("home finishes after the poll bound") { reporter.lastReported == .home }
        XCTAssertEqual(task.completions, [false])
    }

    func testABackgroundTaskOfAnUnpairedPhoneAsksForNoOther() async throws {
        var handler: BackgroundPresenceRefreshScheduler.Handler?
        var submitted = 0
        let scheduler = BackgroundPresenceRefreshScheduler(registerHandler: { handler = $0; return true },
                                                           submit: { _ in submitted += 1 })
        scheduler.register()
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(PresenceFixture.home)
        let location = FakePresenceLocation()
        let polls = SleepGate()
        let reporter = PresenceReporter(api: PresenceAPIRecorder(), location: location, store: store, scheduler: scheduler,
                                        sleep: { try await polls.sleep($0) })
        var isPaired = true
        reporter.target = { isPaired ? PresenceFixture.target : nil }
        reporter.isAllowed = { true }
        scheduler.onRefresh = { await reporter.backgroundRefresh() }
        let run = try XCTUnwrap(handler)

        // Paired, and iOS has not answered with a place: the refresh asks for the next one and waits.
        let initial = submitted
        let waiting = FakeRefreshTask()
        run(waiting)
        try await waitUntil("waiting for a place") {
            let pending = await polls.pending
            return submitted == initial + 1 && pending == 1
        }
        XCTAssertEqual(waiting.completions, [])

        // Unpaired meanwhile: neither this refresh nor one iOS still delivers asks for another.
        let before = submitted
        isPaired = false
        reporter.stop(clearingOptIn: false)
        await polls.releaseAll()
        try await waitUntil("the waiting refresh ended") { waiting.completions == [true] }
        XCTAssertEqual(submitted, before)

        let late = FakeRefreshTask()
        run(late)
        try await waitUntil("a late refresh ended") { late.completions == [true] }
        XCTAssertEqual(submitted, before)
        XCTAssertNil(location.monitored)
    }
}

/// iOS confirms a region some time after it was asked to monitor it.
private final class SlowRegionManager: CLLocationManager {
    var auth: CLAuthorizationStatus = .authorizedAlways
    var requested: [CLRegion] = []
    var registered: Set<CLRegion> = []
    var stopped: [String] = []
    var stateRequested: [CLRegion] = []
    var alwaysRequests = 0
    var whenInUseRequests = 0
    override var authorizationStatus: CLAuthorizationStatus { auth }
    override var monitoredRegions: Set<CLRegion> { registered }
    override func startMonitoring(for region: CLRegion) { requested.append(region) }
    override func stopMonitoring(for region: CLRegion) { stopped.append(region.identifier) }
    override func requestState(for region: CLRegion) { stateRequested.append(region) }
    override func requestAlwaysAuthorization() { alwaysRequests += 1 }
    override func requestWhenInUseAuthorization() { whenInUseRequests += 1 }
}

@MainActor
private final class FailingRollbackTokenStore: DeviceTokenStoring {
    let base: MemoryDeviceTokenStore
    var failNextRollbackSave = false
    var failNextPendingRemoval = false

    init(_ base: MemoryDeviceTokenStore) { self.base = base }
    func load() throws -> StoredReceiptDeviceToken? { base.load() }
    func save(_ token: StoredReceiptDeviceToken) throws { try base.save(token) }
    func clear() throws { try base.clear() }
    func loadPendingRevocations() throws -> [StoredReceiptDeviceToken] { base.loadPendingRevocations() }
    func savePendingRevocations(_ tokens: [StoredReceiptDeviceToken]) throws {
        if failNextPendingRemoval, tokens.count < base.pending.count {
            failNextPendingRemoval = false
            throw DevicePairingError.storage
        }
        try base.savePendingRevocations(tokens)
    }
    func hasPendingRevocationOverflow() throws -> Bool { base.hasPendingRevocationOverflow() }
    func markPendingRevocationOverflow() throws { base.markPendingRevocationOverflow() }
    func loadRotationJournal() throws -> [RotationJournalRecord] { base.loadRotationJournal() }
    func saveRotationJournal(_ records: [RotationJournalRecord]) throws { try base.saveRotationJournal(records) }
    func loadRollbackQuarantine() throws -> [StoredReceiptDeviceToken] { base.loadRollbackQuarantine() }
    func saveRollbackQuarantine(_ tokens: [StoredReceiptDeviceToken]) throws {
        if failNextRollbackSave {
            failNextRollbackSave = false
            throw DevicePairingError.storage
        }
        base.saveRollbackQuarantine(tokens)
    }
    func loadUntrustedExchangeTokens() throws -> [StoredReceiptDeviceToken] { base.loadUntrustedExchangeTokens() }
    func saveUntrustedExchangeTokens(_ tokens: [StoredReceiptDeviceToken]) throws { base.saveUntrustedExchangeTokens(tokens) }
    func loadDeviceExchangeLimits() throws -> [DeviceExchangeLimit] { base.loadDeviceExchangeLimits() }
    func saveDeviceExchangeLimits(_ limits: [DeviceExchangeLimit]) throws { base.saveDeviceExchangeLimits(limits) }
    func migrateAccessibility() -> Bool { true }
}

@MainActor
private final class FakeRefreshTask: BackgroundRefreshTask {
    var expirationHandler: (() -> Void)?
    private(set) var completions: [Bool] = []

    func setTaskCompleted(success: Bool) {
        MainActor.assertIsolated()
        completions.append(success)
    }

    /// Invokes the expiration handler from a background queue, as `BGTaskScheduler` does on iOS.
    func expireFromBackground() async throws {
        let handler = try XCTUnwrap(expirationHandler)
        let box = UncheckedSendableClosure(handler)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                box.call()
                continuation.resume()
            }
        }
    }
}

private struct UncheckedSendableClosure: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}

// MARK: - Locked iPhone and device-only consent (#97)

/// A Keychain that models iOS data protection: before the first unlock nothing is readable; while locked
/// only after-first-unlock items are; unlocked, everything is. Writes record the accessibility class.
@MainActor
private final class LockableKeychain: DeviceTokenKeychain {
    enum Lock { case beforeFirstUnlock, locked, unlocked }
    struct Item: Equatable {
        var data: Data
        var accessible: String
    }

    var lock: Lock = .unlocked
    var failWrites = false
    var failDeletes = false
    var items: [String: Item] = [:]
    private(set) var writtenAttributes: [[String: Any]] = []
    private(set) var deletes = 0

    private static func key(_ query: [String: Any]) -> String {
        "\(query[kSecAttrService as String] as? String ?? "")|\(query[kSecAttrAccount as String] as? String ?? "")"
    }

    func seed(service: String, account: String, data: Data, accessible: String) {
        items["\(service)|\(account)"] = Item(data: data, accessible: accessible)
    }

    func item(service: String, account: String) -> Item? { items["\(service)|\(account)"] }

    private func readable(_ item: Item) -> Bool {
        switch lock {
        case .unlocked: true
        case .locked: item.accessible == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        case .beforeFirstUnlock: false
        }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: CFTypeRef?) {
        guard let item = items[Self.key(query)] else { return (errSecItemNotFound, nil) }
        guard readable(item) else { return (errSecInteractionNotAllowed, nil) }
        return (errSecSuccess, item.data as NSData)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        writtenAttributes.append(attributes)
        let key = Self.key(query)
        guard var item = items[key] else { return errSecItemNotFound }
        guard !failWrites, readable(item) else { return errSecInteractionNotAllowed }
        if let data = attributes[kSecValueData as String] as? Data { item.data = data }
        if let accessible = attributes[kSecAttrAccessible as String] as? String { item.accessible = accessible }
        items[key] = item
        return errSecSuccess
    }

    func add(_ item: [String: Any]) -> OSStatus {
        writtenAttributes.append(item)
        guard !failWrites, lock != .beforeFirstUnlock else { return errSecInteractionNotAllowed }
        let key = Self.key(item)
        guard items[key] == nil else { return errSecDuplicateItem }
        guard let data = item[kSecValueData as String] as? Data,
              let accessible = item[kSecAttrAccessible as String] as? String else { return errSecParam }
        items[key] = Item(data: data, accessible: accessible)
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        deletes += 1
        guard !failDeletes else { return errSecInteractionNotAllowed }
        return items.removeValue(forKey: Self.key(query)) == nil ? errSecItemNotFound : errSecSuccess
    }
}

@MainActor
final class PresenceLockedKeychainTests: XCTestCase {
    private static let deviceService = "ie.klatt.vesta.device-token"
    private static let afterFirstUnlock = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    private static let whenUnlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
    private static let binding = PresenceBinding(origin: PresenceFixture.origin, actor: "owner")

    private func defaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.locked.\(UUID())"))
    }

    // MARK: Accessibility on writes

    func testEveryDeviceTokenAndPresenceWriteIsAfterFirstUnlockThisDeviceOnly() throws {
        let keychain = LockableKeychain()
        let tokens = KeychainDeviceTokenStore(keychain: keychain)
        let token = PresenceFixture.token(presence: true)
        try tokens.save(token)
        try tokens.savePendingRevocations([token])
        try tokens.markPendingRevocationOverflow()
        try tokens.saveRollbackQuarantine([token])
        _ = try tokens.deviceNameSuffix()

        let store = KeychainPresenceHomeStore(defaults: try defaults(), keychain: keychain)
        store.isEnabled = true
        store.binding = Self.binding
        store.account = Self.binding.accountDigest
        try store.saveHome(PresenceFixture.home)

        XCTAssertEqual(keychain.items.count, 7)
        XCTAssertTrue(keychain.items.values.allSatisfy { $0.accessible == Self.afterFirstUnlock })
        for attributes in keychain.writtenAttributes {
            XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, Self.afterFirstUnlock)
            XCTAssertNil(attributes[kSecAttrSynchronizable as String], "Never synced to iCloud")
        }
        XCTAssertEqual(KeychainDeviceTokenStore.accessibility, Self.afterFirstUnlock)
        XCTAssertEqual(KeychainPresenceHomeStore.accessibility, Self.afterFirstUnlock)

        keychain.lock = .locked
        let relaunched = KeychainPresenceHomeStore(defaults: try defaults(), keychain: keychain)
        XCTAssertTrue(relaunched.isAvailable)
        XCTAssertTrue(relaunched.isEnabled)
        XCTAssertEqual(relaunched.binding, Self.binding)
        XCTAssertEqual(relaunched.loadHome(), PresenceFixture.home)
        XCTAssertEqual(try tokens.load(), token)
    }

    // MARK: Migration

    func testMigrationReclassesOldItemsWithoutLosingTheToken() throws {
        let keychain = LockableKeychain()
        let token = PresenceFixture.token(presence: true)
        let tokenData = try JSONEncoder().encode(token)
        let pendingData = try JSONEncoder().encode([token])
        keychain.seed(service: Self.deviceService, account: "receipts", data: tokenData, accessible: Self.whenUnlocked)
        keychain.seed(service: Self.deviceService, account: "receipts-pending-revocations", data: pendingData,
                      accessible: Self.whenUnlocked)
        let store = KeychainDeviceTokenStore(keychain: keychain)
        let pairing = ReceiptPairing(api: PresencePairingStub(issuePresence: true), store: store,
                                     serverURL: { PresenceFixture.origin })

        // Locked: the old class cannot be updated or read. Nothing is lost and nothing is cleared.
        keychain.lock = .locked
        XCTAssertFalse(store.migrateAccessibility())
        pairing.migrateStorageAccessibility()
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(keychain.item(service: Self.deviceService, account: "receipts")?.accessible, Self.whenUnlocked)
        XCTAssertEqual(keychain.deletes, 0)

        // The first unlocked opportunity re-classes every item in place.
        keychain.lock = .unlocked
        pairing.migrateStorageAccessibility()
        XCTAssertEqual(keychain.item(service: Self.deviceService, account: "receipts"),
                       .init(data: tokenData, accessible: Self.afterFirstUnlock))
        XCTAssertEqual(keychain.item(service: Self.deviceService, account: "receipts-pending-revocations"),
                       .init(data: pendingData, accessible: Self.afterFirstUnlock))

        // Done once per process, and idempotent when run again.
        let writes = keychain.writtenAttributes.count
        pairing.migrateStorageAccessibility()
        XCTAssertEqual(keychain.writtenAttributes.count, writes)
        XCTAssertTrue(store.migrateAccessibility())
        XCTAssertEqual(keychain.items.count, 2)

        keychain.lock = .locked
        XCTAssertEqual(try store.load(), token, "Readable on a locked iPhone after the migration")
        XCTAssertEqual(try store.loadPendingRevocations(), [token])
    }

    func testTheDefaultStoreMigrationIsANoOp() {
        XCTAssertTrue(MemoryDeviceTokenStore().migrateAccessibility())
    }

    // MARK: Legacy UserDefaults

    private func legacyOptIn(home: Bool, in defaults: UserDefaults, _ keychain: LockableKeychain) throws {
        defaults.set(true, forKey: KeychainPresenceHomeStore.legacyEnabledKey)
        defaults.set("away", forKey: KeychainPresenceHomeStore.legacyPendingKey)
        defaults.set(Self.binding.accountDigest, forKey: KeychainPresenceHomeStore.legacyAccountKey)
        guard home else { return }
        keychain.seed(service: KeychainPresenceHomeStore.service, account: KeychainPresenceHomeStore.homeAccount,
                      data: try JSONEncoder().encode(PresenceFixture.home), accessible: Self.afterFirstUnlock)
    }

    private func assertNoLegacyKeys(_ defaults: UserDefaults, line: UInt = #line) {
        for key in [KeychainPresenceHomeStore.legacyEnabledKey, KeychainPresenceHomeStore.legacyAccountKey,
                    KeychainPresenceHomeStore.legacyPendingKey] {
            XCTAssertNil(defaults.object(forKey: key), key, line: line)
        }
    }

    func testAnUpgradeOnTheSamePhoneKeepsTheOptInAndHomeWithoutThePendingVote() async throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        try legacyOptIn(home: true, in: defaults, keychain)
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        let location = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let api = PresenceAPIRecorder()
        let reporter = PresenceReporter(api: api, location: location, store: store, scheduler: FakeScheduler(),
                                        backgroundTasks: FakeBackgroundTasks())
        reporter.target = { PresenceFixture.target }
        reporter.isAllowed = { true }

        // Until the account is known nothing is enabled, but nothing is cleared either.
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertFalse(reporter.isIntentKnown())
        reporter.handle(.exited)
        XCTAssertNotNil(location.monitored)

        reporter.bind(Self.binding)
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertTrue(reporter.isIntentKnown())
        XCTAssertTrue(reporter.isMonitoringReady)
        XCTAssertEqual(location.startCount, 0)
        XCTAssertEqual(reporter.binding, Self.binding)
        assertNoLegacyKeys(defaults)
        for _ in 0..<20 { await Task.yield() }
        let calls = await api.states
        XCTAssertEqual(calls, [], "The pending vote is not carried over")

        let relaunched = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        XCTAssertTrue(relaunched.isEnabled)
        XCTAssertEqual(relaunched.loadHome(), PresenceFixture.home)
    }

    func testAnUpgradedAppKeepsItsEnrolledDeviceToken() async throws {
        let phone = try enrolledPhone()
        phone.presenceKeychain.items = [:]
        try legacyOptIn(home: true, in: phone.defaults, phone.presenceKeychain)
        let launch = await phone.launch()
        await launch.app.bootstrap()
        XCTAssertTrue(launch.app.presence.isEnabled)
        let optIns = await launch.pairingAPI.optIns
        XCTAssertEqual(optIns, [], "Not rotated out of the quorum")
        launch.app.enterBackground()
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [.away])
    }

    func testABackupRestoredWithoutTheDeviceOnlyHomeRequiresFreshConsent() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        try legacyOptIn(home: false, in: defaults, keychain)
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        assertNoLegacyKeys(defaults)
        let location = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let reporter = PresenceReporter(api: nil, location: location, store: store)
        XCTAssertNil(location.monitored)
        reporter.bind(Self.binding)
        XCTAssertFalse(reporter.isEnabled)
        reporter.setEnabled(true, for: Self.binding)
        XCTAssertTrue(store.isEnabled, "Fresh consent is recorded device-only")
        XCTAssertNil(defaults.object(forKey: KeychainPresenceHomeStore.legacyEnabledKey))
    }

    func testAnUpgradeUnderAnotherAccountRequiresFreshConsent() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        try legacyOptIn(home: true, in: defaults, keychain)
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        let location = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let reporter = PresenceReporter(api: nil, location: location, store: store)
        reporter.bind(PresenceBinding(origin: PresenceFixture.origin, actor: "second"))
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertNil(location.monitored)
        XCTAssertEqual(keychain.items, [:], "The old home point is deleted")
        assertNoLegacyKeys(defaults)
    }

    func testARemovedEnrollmentSurvivesARelaunchAndAnOptOut() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        XCTAssertNil(store.loadWithdrawal())
        let withdrawal = PresenceWithdrawal(account: Self.binding.accountDigest, deviceID: "test-phone")
        store.saveWithdrawal(withdrawal)
        store.clearConsent()
        let relaunched = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        XCTAssertEqual(relaunched.loadWithdrawal(), withdrawal)
        relaunched.saveWithdrawal(nil)
        XCTAssertNil(relaunched.loadWithdrawal())
    }

    func testALegacyOptInNextToANewHomePointIsNotCarriedOver() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        store.update { $0.consentID = UUID() }
        try store.saveHome(PresenceFixture.home)
        store.clearConsent()
        try legacyOptIn(home: false, in: defaults, keychain)
        XCTAssertNil(KeychainPresenceHomeStore(defaults: defaults, keychain: keychain).legacyAccount)
        assertNoLegacyKeys(defaults)
    }

    func testALegacyOptInWaitsForAReadableAndWritableKeychain() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        try legacyOptIn(home: true, in: defaults, keychain)
        keychain.lock = .beforeFirstUnlock
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        XCTAssertFalse(store.isAvailable)
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        reporter.bind(Self.binding)
        XCTAssertFalse(reporter.isEnabled)

        keychain.lock = .unlocked
        keychain.failWrites = true
        reporter.bind(Self.binding)
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertFalse(reporter.isIntentKnown())
        keychain.failWrites = false
        reporter.bind(Self.binding)
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertTrue(reporter.hasHome)
        assertNoLegacyKeys(defaults)

        // Unpair must not take an intent it can't read for an opt-out: that would delete the home point.
        keychain.lock = .beforeFirstUnlock
        let unread = PresenceReporter(api: nil, location: FakePresenceLocation(),
                                      store: KeychainPresenceHomeStore(defaults: defaults, keychain: keychain))
        XCTAssertFalse(unread.stop(clearingOptIn: false))
        keychain.lock = .unlocked
        XCTAssertTrue(unread.stop(clearingOptIn: false))
        XCTAssertTrue(unread.isUnpaired)
        XCTAssertTrue(unread.hasHome)
    }

    // MARK: A home point belongs to one opt-in

    func testAHomePointThatCouldNotBeDeletedIsIgnoredByTheNextOptIn() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        reporter.setEnabled(true, for: Self.binding)
        try store.saveHome(PresenceFixture.home)
        XCTAssertEqual(store.loadHome(), PresenceFixture.home)

        // Deleting fails, so the opt-out only overwrites the record.
        keychain.failDeletes = true
        XCTAssertTrue(reporter.stop(clearingOptIn: true))
        XCTAssertNotNil(keychain.item(service: KeychainPresenceHomeStore.service, account: KeychainPresenceHomeStore.homeAccount))
        XCTAssertNil(store.loadHome())

        for actor in ["owner", "second"] {
            reporter.stop(clearingOptIn: true)
            reporter.setEnabled(true, for: PresenceBinding(origin: PresenceFixture.origin, actor: actor))
            let relaunched = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
            XCTAssertTrue(relaunched.isEnabled)
            XCTAssertNil(relaunched.loadHome(), "The home of the earlier opt-in")
            XCTAssertFalse(PresenceReporter(api: nil, location: FakePresenceLocation(), store: relaunched).hasHome)
        }
        try store.saveHome(HomeLocation(latitude: 1, longitude: 2))
        XCTAssertEqual(KeychainPresenceHomeStore(defaults: defaults, keychain: keychain).loadHome(),
                       HomeLocation(latitude: 1, longitude: 2))
    }

    func testUnreadableOrCorruptRecordsFailSafe() throws {
        let keychain = LockableKeychain()
        keychain.seed(service: KeychainPresenceHomeStore.service, account: KeychainPresenceHomeStore.stateAccount,
                      data: Data("not json".utf8), accessible: Self.afterFirstUnlock)
        let corrupt = KeychainPresenceHomeStore(defaults: try defaults(), keychain: keychain)
        XCTAssertTrue(corrupt.isAvailable)
        XCTAssertFalse(corrupt.isEnabled)

        // A failed write keeps the last stored record, consent included, and reports the failure.
        corrupt.isEnabled = true
        let stored = keychain.item(service: KeychainPresenceHomeStore.service, account: KeychainPresenceHomeStore.stateAccount)
        keychain.failWrites = true
        XCTAssertFalse(corrupt.update { $0.account = "other" })
        XCTAssertTrue(corrupt.isEnabled)
        XCTAssertNil(corrupt.account)
        XCTAssertEqual(keychain.item(service: KeychainPresenceHomeStore.service,
                                     account: KeychainPresenceHomeStore.stateAccount), stored)
        XCTAssertThrowsError(try corrupt.saveHome(PresenceFixture.home))
        keychain.failWrites = false

        // A binding whose digest does not match the stored account is never offered.
        corrupt.binding = Self.binding
        corrupt.account = "other"
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: corrupt)
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertNil(reporter.binding)
    }

    func testAFailedOptOutIsReportedAsNotCompletedAndCanBeRetried() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        store.update { $0 = PresenceDeviceRecord(isEnabled: true, account: Self.binding.accountDigest, binding: Self.binding) }
        try store.saveHome(PresenceFixture.home)
        let location = FakePresenceLocation()
        let reporter = PresenceReporter(api: nil, location: location, store: store)
        XCTAssertNotNil(location.monitored)

        keychain.failWrites = true
        keychain.failDeletes = true
        reporter.setEnabled(false)
        XCTAssertTrue(reporter.isEnabled, "Not completed until the stored opt-in is gone")
        XCTAssertEqual(reporter.notice, .optOutFailed)
        XCTAssertEqual(reporter.notice?.message.key, DevicePairingError.storage.message.key)
        XCTAssertFalse(reporter.isMonitoringReady)
        XCTAssertNil(location.monitored, "Nothing wakes Vesta meanwhile")
        XCTAssertFalse(KeychainPresenceHomeStore(defaults: defaults, keychain: keychain).isEnabled,
                       "The marker turns it off in a later launch")

        keychain.failWrites = false
        reporter.setEnabled(false)
        XCTAssertFalse(reporter.isEnabled, "Overwriting the record is enough when deleting it still fails")
        XCTAssertNil(reporter.notice)
        XCTAssertFalse(KeychainPresenceHomeStore(defaults: defaults, keychain: keychain).isEnabled)
        XCTAssertNil(defaults.object(forKey: KeychainPresenceHomeStore.optedOutKey))
    }

    func testAFailedOptOutCompletesOnceTheKeychainRecovers() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        reporter.setEnabled(true, for: Self.binding)
        keychain.failWrites = true
        keychain.failDeletes = true
        reporter.setEnabled(false)
        reporter.bind(Self.binding)
        XCTAssertTrue(reporter.isEnabled)
        keychain.failWrites = false
        keychain.failDeletes = false
        reporter.bind(Self.binding)
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertEqual(keychain.items, [:])
    }

    func testASignOutDuringAKeychainFailureNeverBringsTheConsentBackForTheSameAccount() async throws {
        // Storage that recovers before the relaunch, and storage that recovers only after signing in again.
        for recoversBeforeSignIn in [true, false] {
            let phone = try enrolledPhone(token: false)
            try KeychainDeviceTokenStore(keychain: phone.deviceKeychain).save(PresenceFixture.token(presence: false))
            let launch = await phone.launch()
            await launch.app.bootstrap()
            XCTAssertTrue(launch.app.presence.isEnabled)
            phone.presenceKeychain.failWrites = true
            phone.presenceKeychain.failDeletes = true
            let signedOut = await launch.app.signOut()
            XCTAssertTrue(signedOut)
            XCTAssertNotNil(phone.presenceKeychain.item(service: KeychainPresenceHomeStore.service,
                                                        account: KeychainPresenceHomeStore.stateAccount),
                            "Neither deleted nor overwritten")

            func recover() {
                phone.presenceKeychain.failWrites = false
                phone.presenceKeychain.failDeletes = false
            }
            if recoversBeforeSignIn { recover() }
            let relaunched = await phone.launch()
            await relaunched.app.bootstrap()
            await relaunched.app.login(user: "owner", password: "fake-password")
            XCTAssertEqual(relaunched.app.phase, .ready)
            XCTAssertFalse(relaunched.app.presence.isEnabled)
            recover()
            await relaunched.app.refresh()
            XCTAssertFalse(relaunched.app.presence.isEnabled)
            let optIns = await relaunched.pairingAPI.optIns
            XCTAssertFalse(optIns.contains(true))

            let cold = await phone.launch()
            await cold.app.bootstrap()
            XCTAssertFalse(cold.app.presence.isEnabled)
            XCTAssertFalse(cold.app.presence.hasHome)
            XCTAssertNil(phone.defaults.object(forKey: KeychainPresenceHomeStore.optedOutKey), "Cleanup is done")
            XCTAssertNil(phone.presenceStore.loadHome())
            cold.app.setPresenceEnabled(true)
            XCTAssertTrue(phone.presenceStore.isEnabled, "Fresh consent works again")
        }
    }

    func testAnOptInThatCannotBeStoredStaysOff() throws {
        let keychain = LockableKeychain()
        keychain.failWrites = true
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(),
                                        store: KeychainPresenceHomeStore(defaults: try defaults(), keychain: keychain))
        reporter.setEnabled(true, for: Self.binding)
        XCTAssertFalse(reporter.isEnabled)
    }

    func testAFailedCleanupIsRetriedInsteadOfRestoringTheConsent() throws {
        let defaults = try defaults()
        let keychain = LockableKeychain()
        let store = KeychainPresenceHomeStore(defaults: defaults, keychain: keychain)
        let reporter = PresenceReporter(api: nil, location: FakePresenceLocation(), store: store)
        reporter.setEnabled(true, for: Self.binding)
        keychain.failWrites = true
        keychain.failDeletes = true
        XCTAssertFalse(reporter.stop(clearingOptIn: true))
        XCTAssertFalse(reporter.isEnabled)
        keychain.failWrites = false
        keychain.failDeletes = false
        reporter.bind(Self.binding)
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertFalse(KeychainPresenceHomeStore(defaults: defaults, keychain: keychain).isEnabled)
    }

    // MARK: Before the first unlock

    func testAStoreUnreadableBeforeFirstUnlockIsNeverClearedAndLoadsLater() async throws {
        let keychain = LockableKeychain()
        let setup = KeychainPresenceHomeStore(defaults: try defaults(), keychain: keychain)
        setup.isEnabled = true
        setup.account = Self.binding.accountDigest
        setup.binding = Self.binding
        try setup.saveHome(PresenceFixture.home)
        let saved = keychain.items

        keychain.lock = .beforeFirstUnlock
        let store = KeychainPresenceHomeStore(defaults: try defaults(), keychain: keychain)
        XCTAssertFalse(store.isAvailable)
        store.isEnabled = false
        let location = FakePresenceLocation(alreadyMonitoring: PresenceFixture.home)
        let api = PresenceAPIRecorder()
        let reporter = PresenceReporter(api: api, location: location, store: store, scheduler: FakeScheduler(),
                                        backgroundTasks: FakeBackgroundTasks())
        reporter.target = { PresenceFixture.target }
        reporter.isAllowed = { true }
        reporter.bind(Self.binding)
        reporter.handle(.exited)
        reporter.refresh()
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertEqual(keychain.items, saved, "Nothing is cleared or overwritten while unreadable")
        XCTAssertNotNil(location.monitored, "The region keeps monitoring")

        keychain.lock = .locked
        location.answer = .away
        reporter.deliverPending()
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertTrue(reporter.isMonitoringReady)
        try await waitUntil("current place delivered") { await api.states.first == .away }
    }

    // MARK: Background report from the device-only stores

    /// One iPhone across launches: its Keychains and defaults outlive each `launch()`.
    @MainActor
    private struct Phone {
        let defaults: UserDefaults
        let sessions = HookedSessionKeychain()
        let deviceKeychain = LockableKeychain()
        let presenceKeychain = LockableKeychain()

        var backendURLs: BackendURLStore { BackendURLStore(userDefaults: defaults) }
        var sessionStore: CredentialSessionStore { CredentialSessionStore(backendURLStore: backendURLs, keychain: sessions) }
        var presenceStore: KeychainPresenceHomeStore { KeychainPresenceHomeStore(defaults: defaults, keychain: presenceKeychain) }

        func setLocked(_ locked: Bool) {
            sessions.base.setLocked(locked)
            deviceKeychain.lock = locked ? .locked : .unlocked
            presenceKeychain.lock = locked ? .locked : .unlocked
        }

        func launch(user: String = "owner") async -> Launch {
            let presenceStore = presenceStore
            let api = PresenceAPIRecorder()
            let presence = PresenceReporter(api: api, location: FakePresenceLocation(), store: presenceStore,
                                            scheduler: FakeScheduler(), backgroundTasks: FakeBackgroundTasks(),
                                            sleep: { _ in try Task.checkCancellation(); await Task.yield() })
            let pairingAPI = PresencePairingStub(issuePresence: true)
            let pairing = ReceiptPairing(api: pairingAPI, store: KeychainDeviceTokenStore(keychain: deviceKeychain),
                                         serverURL: { PresenceFixture.origin })
            let mock = MockHestiaAPI()
            await mock.setFeatures(PresenceFixture.features)
            await mock.setCapabilities(PresenceFixture.capabilities(presence: true, user: user))
            let app = AppState(api: mock, receiptPairing: pairing, sessionStore: sessionStore,
                               events: { _ in AsyncStream { $0.finish() } }, presence: presence)
            return Launch(app: app, api: api, pairing: pairing, pairingAPI: pairingAPI, mock: mock, presenceStore: presenceStore)
        }
    }

    private struct Launch {
        let app: AppState
        let api: PresenceAPIRecorder
        let pairing: ReceiptPairing
        let pairingAPI: PresencePairingStub
        let mock: MockHestiaAPI
        let presenceStore: KeychainPresenceHomeStore
    }

    /// An unlocked iPhone, signed in and opted in, with an enrolled device token.
    private func enrolledPhone(binding: PresenceBinding = binding, migrated: Bool = true, token: Bool = true) throws -> Phone {
        let phone = Phone(defaults: try defaults())
        try phone.sessionStore.commitAuthoritative(origin: PresenceFixture.origin, actor: "owner", token: "v2.presence.session")
        if token {
            phone.deviceKeychain.seed(service: Self.deviceService, account: "receipts",
                                      data: try JSONEncoder().encode(PresenceFixture.token(presence: true)),
                                      accessible: migrated ? Self.afterFirstUnlock : Self.whenUnlocked)
        }
        let setup = phone.presenceStore
        setup.update { $0 = PresenceDeviceRecord(isEnabled: true, account: binding.accountDigest, binding: binding) }
        try setup.saveHome(PresenceFixture.home)
        return phone
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } }

    /// A region exit in a fresh, locked launch.
    private func lockedExit(_ phone: Phone) async -> [ReportedPresence] {
        phone.setLocked(true)
        let launch = await phone.launch()
        launch.app.presence.handle(.exited)
        await settle()
        return await launch.api.states
    }

    /// A cold launch while locked: the session record (unlocked-only) cannot be read, the device token
    /// and presence record are read from their after-first-unlock items.
    func testALockedColdRegionWakeReportsAwayFromTheDeviceOnlyStores() async throws {
        for bootstrap in [false, true] {
            let phone = try enrolledPhone()
            phone.setLocked(true)
            let launch = await phone.launch()
            if bootstrap { await launch.app.bootstrap() }
            XCTAssertTrue(launch.app.presence.isMonitoringReady)
            launch.app.presence.handle(.exited)
            try await waitUntil("away reported while locked") { await launch.api.states == [.away] }
            let targets = await launch.api.targets
            XCTAssertEqual(targets, [PresenceFixture.target])
            try await waitUntil("accepted") { launch.app.presence.unsentState == nil }
        }
    }

    func testALockedWakeWithAnotherAccountsBindingSendsNothing() async throws {
        let phone = try enrolledPhone(binding: PresenceBinding(origin: PresenceFixture.origin, actor: "second"))
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [], "The device token belongs to another actor")
    }

    func testBootstrapMigratesAnOldTokenAndLaterLockedWakesReport() async throws {
        let phone = try enrolledPhone(migrated: false)
        let launch = await phone.launch()
        await launch.app.bootstrap()
        XCTAssertEqual(phone.deviceKeychain.item(service: Self.deviceService, account: "receipts")?.accessible, Self.afterFirstUnlock)
        launch.app.enterBackground()
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [.away])
    }

    func testALockedBootstrapKeepsTheOldTokenAndTheForegroundRetriesTheMigration() async throws {
        let phone = try enrolledPhone(migrated: false)
        phone.setLocked(true)
        let launch = await phone.launch()
        await launch.app.bootstrap()
        launch.app.presence.handle(.exited)
        await settle()
        let none = await launch.api.states
        XCTAssertEqual(none, [], "errSecInteractionNotAllowed: nothing sent yet")
        XCTAssertEqual(launch.app.presence.unsentState, .away, "The vote is kept for a retry")
        XCTAssertEqual(phone.deviceKeychain.deletes, 0, "A locked read never unpairs or clears")
        XCTAssertEqual(phone.deviceKeychain.item(service: Self.deviceService, account: "receipts")?.accessible, Self.whenUnlocked)

        phone.setLocked(false)
        launch.app.enterForeground()
        XCTAssertEqual(phone.deviceKeychain.item(service: Self.deviceService, account: "receipts")?.accessible, Self.afterFirstUnlock)
        try await waitUntil("retried once readable") { await launch.api.states.first == .away }
        try await waitUntil("accepted") { launch.app.presence.unsentState == nil }
        launch.app.enterBackground()
    }

    // MARK: Interrupted sign-out or account switch

    /// Runs `action` and returns the Keychains as they were when the session change reached its own write,
    /// which is all a process that exits right there leaves behind.
    private func interrupt(_ phone: Phone, at mutation: TestSessionKeychain.Mutation, restoring: Bool = true,
                           _ action: () async -> Void) async throws {
        let box = InterruptBox()
        phone.sessions.hook.withLock {
            $0 = { performed in
                guard performed == mutation else { return }
                MainActor.assumeIsolated {
                    if box.left == nil { box.left = (phone.deviceKeychain.items, phone.presenceKeychain.items) }
                }
            }
        }
        await action()
        phone.sessions.hook.withLock { $0 = nil }
        let state = try XCTUnwrap(box.left)
        guard restoring else {
            XCTAssertNotNil(state.device["\(Self.deviceService)|receipts-pending-revocations"], "The change got as far as staging")
            return
        }
        phone.deviceKeychain.items = state.device
        phone.presenceKeychain.items = state.presence
    }

    func testASignOutInterruptedAfterItsCommitNeverReportsAgain() async throws {
        let phone = try enrolledPhone()
        let launch = await phone.launch()
        await launch.app.bootstrap()
        try await interrupt(phone, at: .delete(.authoritative)) { _ = await launch.app.signOut() }
        XCTAssertTrue(phone.presenceStore.isEnabled, "The process ended before presence was cleaned up")
        XCTAssertNil(phone.presenceStore.binding, "The stop marker was stored before the commit")

        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [])

        phone.setLocked(false)
        let relaunched = await phone.launch()
        await relaunched.app.bootstrap()
        XCTAssertFalse(relaunched.app.presence.isEnabled, "The sign-out finishes once the session can be read")
        XCTAssertFalse(phone.presenceStore.isEnabled)
        XCTAssertNil(phone.presenceStore.loadHome())
        try await waitUntil("the ended session's token is revoked") {
            await relaunched.pairingAPI.revokedTokens == [PresenceFixture.credential.token]
        }
        XCTAssertNil(phone.deviceKeychain.item(service: Self.deviceService, account: "receipts"))
    }

    func testAnAccountSwitchInterruptedAfterItsCommitNeverReportsToTheOldAccount() async throws {
        let phone = try enrolledPhone()
        let launch = await phone.launch()
        await launch.app.bootstrap()
        await launch.mock.setCapabilities(PresenceFixture.capabilities(presence: true, user: "second"))
        try await interrupt(phone, at: .write(.authoritative)) {
            await launch.app.login(user: "second", password: "fake-password")
        }
        XCTAssertNil(phone.presenceStore.binding)
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [])

        phone.setLocked(false)
        let relaunched = await phone.launch(user: "second")
        await relaunched.app.bootstrap()
        XCTAssertFalse(relaunched.app.presence.isEnabled)
        let optIns = await relaunched.pairingAPI.optIns
        XCTAssertFalse(optIns.contains(true))
    }

    func testAnAccountSwitchIsRefusedUntilTheOldBindingIsDurablyRemoved() async throws {
        let phone = try enrolledPhone()
        phone.presenceKeychain.lock = .beforeFirstUnlock
        let launch = await phone.launch(user: "owner")
        await launch.app.bootstrap()
        // A leftover intent reserves the old token, so the switch cannot stage it for revocation.
        let token = PresenceFixture.token(presence: true)
        let devices = KeychainDeviceTokenStore(keychain: phone.deviceKeychain)
        try devices.saveRotationJournal([RotationJournalRecord(
            state: .intent, server: token.server, capturedActor: "owner", expectedOwnerKey: token.ownerKey,
            slotTokenID: token.credential.tokenID, priorToken: token
        )])
        let before = phone.sessions.base.storedData(for: .authoritative)

        // Unreadable record, then a readable one that cannot be written.
        for (lock, failWrites) in [(LockableKeychain.Lock.beforeFirstUnlock, false), (.unlocked, true)] {
            phone.presenceKeychain.lock = lock
            phone.presenceKeychain.failWrites = failWrites
            await launch.app.login(user: "second", password: "fake-password")
            XCTAssertEqual(launch.app.sessionStorageError, .credentialStorage)
            let signedOut = await launch.app.signOut()
            XCTAssertFalse(signedOut)
            XCTAssertEqual(phone.sessions.base.storedData(for: .authoritative), before, "The old session is still the stored one")
            XCTAssertEqual(try devices.loadPendingRevocations(), [])
        }

        // Once the binding can be removed the switch commits; a process exit right there reports nothing.
        phone.presenceKeychain.failWrites = false
        await launch.mock.setCapabilities(PresenceFixture.capabilities(presence: true, user: "second"))
        try await interrupt(phone, at: .write(.authoritative)) {
            await launch.app.login(user: "second", password: "fake-password")
        }
        XCTAssertNotEqual(phone.sessions.base.storedData(for: .authoritative), before)
        XCTAssertEqual(try devices.load(), token, "Neither staged nor cleared: only the missing binding blocks it")
        XCTAssertEqual(try devices.loadPendingRevocations(), [])
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [])
    }

    func testAPresenceKeychainFailureNeverBlocksSignInOrSignOutWithoutAPresenceToken() async throws {
        for (lock, failWrites) in [(LockableKeychain.Lock.beforeFirstUnlock, false), (.unlocked, true)] {
            let phone = try enrolledPhone(token: false)
            // The journal reserves nothing and the installed token cannot report.
            try KeychainDeviceTokenStore(keychain: phone.deviceKeychain).save(PresenceFixture.token(presence: false))
            phone.presenceKeychain.lock = lock
            let launch = await phone.launch()
            await launch.app.bootstrap()
            phone.presenceKeychain.failWrites = failWrites
            phone.presenceKeychain.failDeletes = failWrites
            await launch.mock.setCapabilities(PresenceFixture.capabilities(presence: true, user: "second"))
            await launch.app.login(user: "second", password: "fake-password")
            XCTAssertNil(launch.app.sessionStorageError)
            XCTAssertFalse(launch.app.presence.isEnabled)
            let signedOut = await launch.app.signOut()
            XCTAssertTrue(signedOut)
            XCTAssertNil(phone.sessions.base.storedData(for: .authoritative))

            phone.presenceKeychain.lock = .unlocked
            launch.app.presence.refresh()
            XCTAssertFalse(launch.app.presence.isEnabled, "A withdrawn opt-in is not loaded back")
        }
    }

    func testOnlyAnExchangeThatAskedForPresenceCountsAsOneThatMayReport() async throws {
        for optedIn in [false, true] {
            let phone = try enrolledPhone(token: false)
            if !optedIn { phone.presenceKeychain.items = [:] }
            let launch = await phone.launch()
            await launch.pairingAPI.hold()
            let connecting = Task { await launch.app.bootstrap() }
            try await waitUntil("held exchange") { await launch.pairingAPI.isHeld }
            let asked = await launch.pairingAPI.optIns
            XCTAssertEqual(asked, [optedIn])
            XCTAssertEqual(launch.pairing.mayReportPresence, optedIn)
            let signedOut = await launch.app.signOut()
            XCTAssertTrue(signedOut)
            await launch.pairingAPI.release()
            await connecting.value
            XCTAssertFalse(launch.pairing.mayReportPresence)
        }
    }

    func testATokenThatCannotBeReadCountsAsOneThatMayReport() throws {
        let phone = try enrolledPhone()
        let pairing = ReceiptPairing(api: PresencePairingStub(issuePresence: true),
                                     store: KeychainDeviceTokenStore(keychain: phone.deviceKeychain),
                                     serverURL: { PresenceFixture.origin })
        XCTAssertTrue(pairing.mayReportPresence)
        phone.deviceKeychain.items = [:]
        XCTAssertFalse(pairing.mayReportPresence)
        phone.deviceKeychain.seed(service: Self.deviceService, account: "receipts", data: Data(), accessible: Self.whenUnlocked)
        phone.deviceKeychain.lock = .locked
        XCTAssertTrue(pairing.mayReportPresence)
    }

    func testASessionChangeThatFailsToCommitKeepsTheOptInAndTheToken() async throws {
        for signOut in [true, false] {
            let phone = try enrolledPhone()
            let launch = await phone.launch()
            await launch.app.bootstrap()
            try await interrupt(phone, at: signOut ? .delete(.authoritative) : .write(.authoritative), restoring: false) {
                phone.sessions.base.failNext(signOut ? .delete(.authoritative) : .write(.authoritative))
                if signOut { _ = await launch.app.signOut() } else {
                    await launch.app.login(user: "second", password: "fake-password")
                }
            }
            XCTAssertTrue(launch.app.presence.isEnabled)
            XCTAssertEqual(phone.presenceStore.binding, Self.binding)
            let devices = KeychainDeviceTokenStore(keychain: phone.deviceKeychain)
            XCTAssertEqual(try devices.loadPendingRevocations(), [], "The staging is undone with the binding")

            let calls = await lockedExit(phone)
            XCTAssertEqual(calls, [.away], "Locked wakes keep reporting for the account that stayed")

            phone.setLocked(false)
            await launch.mock.setCapabilitiesError(.unauthorized)
            await launch.app.refresh()
            XCTAssertEqual(launch.app.phase, .needsAuth)
            await settle()
            let revoked = await launch.pairingAPI.revokedTokens
            XCTAssertEqual(revoked, [], "A later 401 does not revoke it")
            XCTAssertEqual(try devices.load(), PresenceFixture.token(presence: true))
        }
    }

    func testASessionChangeInterruptedBeforeItsCommitIsUndoneOnTheNextUnlockedLaunch() async throws {
        let phone = try enrolledPhone()
        let launch = await phone.launch()
        await launch.app.bootstrap()
        try await interrupt(phone, at: .write(.authoritative)) {
            phone.sessions.base.failNext(.write(.authoritative))
            await launch.app.login(user: "second", password: "fake-password")
        }
        let devices = KeychainDeviceTokenStore(keychain: phone.deviceKeychain)
        XCTAssertEqual(try devices.loadPendingRevocations().map(\.credential), [PresenceFixture.credential])
        let blocked = await lockedExit(phone)
        XCTAssertEqual(blocked, [], "Not certain which session is in place: nothing reports")

        phone.setLocked(false)
        let relaunched = await phone.launch()
        await relaunched.app.bootstrap()
        XCTAssertEqual(try devices.loadPendingRevocations(), [])
        XCTAssertEqual(phone.presenceStore.binding, Self.binding)
        relaunched.app.enterBackground()
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [.away])
    }

    func testATokenStagedForRevocationIsRejectedWithoutASession() async throws {
        let phone = try enrolledPhone()
        phone.setLocked(true)
        let launch = await phone.launch()
        let bound = BoundSession(origin: PresenceFixture.origin, actor: "owner", token: "")
        XCTAssertNotNil(launch.pairing.presenceCredential(for: bound, afterSessionExpiry: true))
        XCTAssertNotNil(try launch.pairing.stageActiveDetachment(launch.pairing.currentActiveToken()))
        XCTAssertNil(launch.pairing.presenceCredential(for: bound, afterSessionExpiry: true))
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [])
    }

    // MARK: A record that becomes readable after another account signed in

    func testARecoveredRecordNeverCarriesConsentIntoAnotherAccount() async throws {
        let phone = try enrolledPhone(token: false)
        try phone.sessionStore.commitAuthoritative(origin: PresenceFixture.origin, actor: "second", token: "v2.second.session")
        phone.presenceKeychain.lock = .beforeFirstUnlock
        let launch = await phone.launch(user: "second")
        XCTAssertFalse(launch.presenceStore.isAvailable)
        await launch.app.bootstrap()
        XCTAssertEqual(launch.app.phase, .ready)

        phone.presenceKeychain.lock = .unlocked
        launch.app.presence.refresh()
        XCTAssertFalse(launch.app.presence.isEnabled, "The first account's consent is not the second's")
        XCTAssertFalse(phone.presenceStore.isEnabled)
        XCTAssertNil(phone.presenceStore.loadHome())
        _ = try? await launch.app.pairReceiptsByExchange()
        let optIns = await launch.pairingAPI.optIns
        XCTAssertFalse(optIns.isEmpty)
        XCTAssertFalse(optIns.contains(true))
        XCTAssertFalse(launch.app.presence.isEnabled(for: nil))
    }

    func testARecoveredRecordOfTheSameAccountIsKept() async throws {
        let phone = try enrolledPhone()
        phone.presenceKeychain.lock = .beforeFirstUnlock
        let launch = await phone.launch()
        await launch.app.bootstrap()
        XCTAssertFalse(launch.app.presence.isEnabled)
        let optIns = await launch.pairingAPI.optIns
        XCTAssertEqual(optIns, [], "An unreadable opt-in never rotates presence.report away")
        phone.presenceKeychain.lock = .unlocked
        launch.app.presence.refresh()
        XCTAssertTrue(launch.app.presence.isEnabled)
        XCTAssertEqual(phone.presenceStore.binding, Self.binding)
    }

    // MARK: Session expiry across launches

    func testAnExpiredSessionKeepsReportingAfterAnUnlockedRelaunch() async throws {
        let phone = try enrolledPhone()
        let launch = await phone.launch()
        await launch.app.bootstrap()
        await launch.mock.setCapabilitiesError(.unauthorized)
        await launch.app.refresh()
        XCTAssertEqual(launch.app.phase, .needsAuth)
        XCTAssertNil(phone.sessions.base.storedData(for: .authoritative), "The 401 removed the stored session")

        // Offline, so this launch sees no 401 of its own.
        let relaunched = await phone.launch()
        await relaunched.mock.setProbeError(URLError(.notConnectedToInternet))
        await relaunched.app.bootstrap()
        let requests = await relaunched.mock.capabilityRequests
        XCTAssertEqual(requests, [])
        XCTAssertTrue(relaunched.app.presence.isEnabled)
        relaunched.app.presence.handle(.exited)
        try await waitUntil("reported after the relaunch") { await relaunched.api.states == [.away] }
        let targets = await relaunched.api.targets
        XCTAssertEqual(targets, [PresenceFixture.target])

        let signedOut = await relaunched.app.signOut()
        XCTAssertTrue(signedOut)
        let calls = await lockedExit(phone)
        XCTAssertEqual(calls, [], "An explicit sign-out still ends it")
    }

    // MARK: Binding only with consent

    func testACapabilityRefreshAfterOptOutDoesNotRecreateTheBinding() async throws {
        let phone = try enrolledPhone()
        let launch = await phone.launch()
        await launch.app.bootstrap()
        XCTAssertEqual(phone.presenceStore.binding, Self.binding)
        launch.app.setPresenceEnabled(false)
        await launch.app.refresh()
        XCTAssertEqual(phone.presenceStore.record, PresenceDeviceRecord())
        XCTAssertNil(launch.app.presence.binding)
    }
}

@MainActor
private final class InterruptBox {
    var left: (device: [String: LockableKeychain.Item], presence: [String: LockableKeychain.Item])?
}

/// Calls `hook` with each mutation before performing it.
private final class HookedSessionKeychain: SessionKeychain, Sendable {
    let base = TestSessionKeychain()
    let hook = OSAllocatedUnfairLock<(@Sendable (TestSessionKeychain.Mutation) -> Void)?>(initialState: nil)

    func read(_ account: SessionKeychainAccount) throws -> Data? { try base.read(account) }

    func write(_ data: Data, to account: SessionKeychainAccount) throws {
        hook.withLock { $0 }?(.write(account))
        try base.write(data, to: account)
    }

    func delete(_ account: SessionKeychainAccount) throws {
        hook.withLock { $0 }?(.delete(account))
        try base.delete(account)
    }
}

private actor RetryDelayGate {
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var waits = 0
    var isWaiting: Bool { gate != nil }

    func wait() async {
        waits += 1
        await withCheckedContinuation { gate = $0 }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}
