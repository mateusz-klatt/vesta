import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
import os
@testable import Vesta

/// An in-memory queue store that can refuse writes, like a locked Keychain.
final class MemoryPendingLogoutStore: PendingLogoutStore, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (entries: [PendingLogout](), locked: false))

    init(_ entries: [PendingLogout] = []) { state.withLock { $0.entries = entries } }

    var entries: [PendingLogout] { state.withLock { $0.entries } }
    func setLocked(_ locked: Bool) { state.withLock { $0.locked = locked } }

    func load() throws -> [PendingLogout] {
        try state.withLock {
            guard !$0.locked else { throw SessionKeychainError.locked }
            return $0.entries
        }
    }

    func save(_ entries: [PendingLogout]) throws {
        try state.withLock {
            guard !$0.locked else { throw SessionKeychainError.locked }
            $0.entries = entries
        }
    }
}

final class TestLogoutClock: @unchecked Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// Answers `POST /api/logout` with scripted statuses or errors and records where each request went.
private final class LogoutTransport: ClientTransport, @unchecked Sendable {
    enum Reply: Sendable {
        case status(Int)
        case failure(URLError)
    }

    struct Request: Equatable, Sendable {
        let operation: String
        let origin: URL
        let authorization: String?
    }

    private let state: OSAllocatedUnfairLock<(replies: [Reply], requests: [Request])>

    init(_ replies: [Reply]) { state = OSAllocatedUnfairLock(initialState: (replies, [])) }

    var requests: [Request] { state.withLock { $0.requests } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        let reply: Reply = state.withLock {
            $0.requests.append(.init(operation: operationID, origin: baseURL,
                                     authorization: request.headerFields[.authorization]))
            return $0.replies.isEmpty ? .status(200) : $0.replies.removeFirst()
        }
        switch reply {
        case .failure(let error):
            throw error
        case .status(let code):
            var response = HTTPResponse(status: .init(code: code))
            response.headerFields[.contentType] = "application/json"
            let body = code == 200 ? #"{"ok":true}"# : #"{"ok":false,"error":"logout_unavailable"}"#
            return (response, HTTPBody(body))
        }
    }
}

/// A scripted logout sender whose next request can be held until released.
private actor LogoutSender {
    struct Sent: Equatable, Sendable {
        let token: String
        let origin: URL
    }

    private(set) var sent: [Sent] = []
    private var outcomes: [LogoutOutcome]
    private var hold = false
    private var gate: CheckedContinuation<Void, Never>?

    init(_ outcomes: [LogoutOutcome] = []) { self.outcomes = outcomes }

    var isHeld: Bool { gate != nil }
    func holdNext() { hold = true }
    func release() {
        gate?.resume()
        gate = nil
    }

    func send(_ token: String, _ origin: URL) async -> LogoutOutcome {
        sent.append(.init(token: token, origin: origin))
        let outcome = outcomes.isEmpty ? LogoutOutcome.revoked : outcomes.removeFirst()
        if hold {
            hold = false
            await withCheckedContinuation { gate = $0 }
        }
        return outcome
    }
}

/// One in-memory Keychain item that records the service and accessibility of every call.
private final class RecordingPendingLogoutKeychain: PendingLogoutKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var _status: OSStatus?
    private(set) var services: [String] = []
    private(set) var addedAccessibility: [String] = []
    private(set) var updatedAccessibility: [String] = []

    /// Forces every call to answer with this status.
    var status: OSStatus? {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }

    private func record(_ query: [String: Any]) {
        if let service = query[kSecAttrService as String] as? String { services.append(service) }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: CFTypeRef?) {
        lock.withLock {
            record(query)
            if let forced = _status { return (forced, nil) }
            guard let data else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as NSData)
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            record(query)
            if let forced = _status { return forced }
            updatedAccessibility.append(attributes[kSecAttrAccessible as String] as? String ?? "")
            guard data != nil else { return errSecItemNotFound }
            data = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock {
            record(item)
            if let forced = _status { return forced }
            addedAccessibility.append(item[kSecAttrAccessible as String] as? String ?? "")
            data = item[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            record(query)
            if let forced = _status { return forced }
            defer { data = nil }
            return data == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}

private let origin = URL(string: "https://hestia.example")!
private let otherOrigin = URL(string: "https://hestia.example:8443")!

final class LogoutRetryQueueTests: XCTestCase {

    private func makeQueue(
        store: MemoryPendingLogoutStore, clock: TestLogoutClock, transport: LogoutTransport,
        live: @escaping @Sendable (String) -> Bool = { _ in false }
    ) -> LogoutRetryQueue {
        let api = APIClient(transport: transport)
        return LogoutRetryQueue(store: store, send: { await api.remoteLogout(token: $0, origin: $1) },
                                isLive: live, now: { clock.now })
    }

    private func makeQueue(
        store: MemoryPendingLogoutStore, clock: TestLogoutClock, sender: LogoutSender,
        live: @escaping @Sendable (String) -> Bool = { _ in false }
    ) -> LogoutRetryQueue {
        LogoutRetryQueue(store: store, send: { await sender.send($0, $1) }, isLive: live, now: { clock.now })
    }

    // MARK: - Status mapping

    func testLogoutStatusesMapToOutcomes() async {
        let cases: [(LogoutTransport.Reply, LogoutOutcome)] = [
            (.status(200), .revoked), (.status(401), .revoked), (.status(503), .retry),
            (.status(408), .retry), (.status(429), .retry), (.status(502), .retry), (.status(504), .retry), (.status(500), .rejected),
            (.status(400), .rejected), (.status(403), .rejected), (.status(404), .rejected),
            (.failure(URLError(.notConnectedToInternet)), .retry), (.failure(URLError(.timedOut)), .retry),
            (.failure(URLError(.cannotConnectToHost)), .retry),
        ]
        for (reply, expected) in cases {
            let api = APIClient(transport: LogoutTransport([reply]))
            let outcome = await api.remoteLogout(token: "synthetic-token", origin: origin)
            XCTAssertEqual(outcome, expected, "\(reply)")
        }
    }

    // MARK: - Queue behaviour

    func test503IsQueuedThenRetriedLaterUntil200Dequeues() async {
        let store = MemoryPendingLogoutStore()
        let clock = TestLogoutClock()
        let transport = LogoutTransport([.status(503), .status(200)])
        let queue = makeQueue(store: store, clock: clock, transport: transport)

        await queue.revoke(token: "old-token", origin: otherOrigin)
        XCTAssertEqual(store.entries.map(\.token), ["old-token"])
        XCTAssertEqual(store.entries.first?.attempts, 1)
        XCTAssertEqual(store.entries.first?.notBefore, clock.now.addingTimeInterval(30))

        await queue.retryDue()
        XCTAssertEqual(transport.requests.count, 1, "the backoff has not elapsed")

        clock.advance(30)
        await queue.retryDue()
        XCTAssertTrue(store.entries.isEmpty)
        let logout = LogoutTransport.Request(operation: Operations.Logout.id, origin: otherOrigin,
                                             authorization: "Bearer old-token")
        XCTAssertEqual(transport.requests, [logout, logout], "every retry goes to the bearer's own origin")
    }

    func test401Dequeues() async {
        let store = MemoryPendingLogoutStore()
        let transport = LogoutTransport([.status(401)])
        let queue = makeQueue(store: store, clock: TestLogoutClock(), transport: transport)

        await queue.revoke(token: "old-token", origin: origin)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func test400DropsWithoutRetry() async {
        let store = MemoryPendingLogoutStore()
        let clock = TestLogoutClock()
        let transport = LogoutTransport([.status(400)])
        let queue = makeQueue(store: store, clock: clock, transport: transport)

        await queue.revoke(token: "old-token", origin: origin)
        XCTAssertTrue(store.entries.isEmpty)
        clock.advance(7200)
        await queue.retryDue()
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testNetworkErrorRetriesWithBackoff() async {
        let store = MemoryPendingLogoutStore()
        let clock = TestLogoutClock()
        let transport = LogoutTransport([.failure(URLError(.notConnectedToInternet)), .failure(URLError(.timedOut)),
                                         .status(200)])
        let queue = makeQueue(store: store, clock: clock, transport: transport)

        await queue.revoke(token: "old-token", origin: origin)
        XCTAssertEqual(store.entries.first?.attempts, 1)

        clock.advance(30)
        await queue.retryDue()
        XCTAssertEqual(store.entries.first?.attempts, 2)
        XCTAssertEqual(store.entries.first?.notBefore, clock.now.addingTimeInterval(60), "the delay doubles")

        clock.advance(59)
        await queue.retryDue()
        XCTAssertEqual(transport.requests.count, 2)

        clock.advance(1)
        await queue.retryDue()
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testBackoffIsCapped() {
        XCTAssertEqual(LogoutRetryQueue.backoff(attempts: 1), 30)
        XCTAssertEqual(LogoutRetryQueue.backoff(attempts: 2), 60)
        XCTAssertEqual(LogoutRetryQueue.backoff(attempts: 8), 3600)
        XCTAssertEqual(LogoutRetryQueue.backoff(attempts: 1000), 3600)
    }

    func testQueuedBearerEqualToTheCurrentSessionIsNeverSent() async {
        let clock = TestLogoutClock()
        let store = MemoryPendingLogoutStore([
            .init(origin: origin, token: "live-token", attempts: 1, notBefore: clock.now),
            .init(origin: origin, token: "old-token", attempts: 1, notBefore: clock.now),
        ])
        let sender = LogoutSender()
        let queue = makeQueue(store: store, clock: clock, sender: sender, live: { $0 == "live-token" })

        await queue.retryDue()
        await queue.revoke(token: "live-token", origin: origin)

        let sent = await sender.sent
        XCTAssertEqual(sent, [.init(token: "old-token", origin: origin)])
        XCTAssertTrue(store.entries.isEmpty, "the live bearer is dropped from the queue, never revoked")
    }

    func testQueueKeepsOnlyTheNewestEntries() async {
        let store = MemoryPendingLogoutStore()
        let sender = LogoutSender(Array(repeating: .retry, count: 12))
        let queue = makeQueue(store: store, clock: TestLogoutClock(), sender: sender)

        for index in 0..<12 { await queue.revoke(token: "token-\(index)", origin: origin) }

        XCTAssertEqual(store.entries.count, LogoutRetryQueue.capacity)
        XCTAssertEqual(store.entries.map(\.token), (4..<12).map { "token-\($0)" })
    }

    func testLockedStoreStillTriesOnce() async {
        let store = MemoryPendingLogoutStore()
        store.setLocked(true)
        let sender = LogoutSender([.retry])
        let queue = makeQueue(store: store, clock: TestLogoutClock(), sender: sender)

        await queue.revoke(token: "old-token", origin: origin)
        let sent = await sender.sent
        XCTAssertEqual(sent.count, 1)
    }

    func testBearerThatBecomesLiveDuringTheSendIsDroppedOnRetry() async throws {
        let clock = TestLogoutClock()
        let store = MemoryPendingLogoutStore([.init(origin: origin, token: "old-token", attempts: 1, notBefore: clock.now)])
        let live = OSAllocatedUnfairLock<String?>(initialState: nil)
        let sender = LogoutSender([.retry])
        await sender.holdNext()
        let queue = makeQueue(store: store, clock: clock, sender: sender, live: { token in live.withLock { $0 == token } })

        let pass = Task { await queue.retryDue() }
        try await waitUntil("the held logout") { await sender.isHeld }
        // A sign-in commits the same bearer while its logout is in flight.
        live.withLock { $0 = "old-token" }
        await sender.release()
        await pass.value

        XCTAssertTrue(store.entries.isEmpty, "a live bearer is never kept for a later logout")
        let sent = await sender.sent
        XCTAssertEqual(sent.count, 1)
    }

    func testRetryKeepsTheEntryWhenADifferentBearerBecomesLive() async throws {
        let clock = TestLogoutClock()
        let store = MemoryPendingLogoutStore([.init(origin: origin, token: "old-token", attempts: 1, notBefore: clock.now)])
        let live = OSAllocatedUnfairLock<String?>(initialState: nil)
        let sender = LogoutSender([.retry])
        await sender.holdNext()
        let queue = makeQueue(store: store, clock: clock, sender: sender, live: { token in live.withLock { $0 == token } })

        let pass = Task { await queue.retryDue() }
        try await waitUntil("the held logout") { await sender.isHeld }
        live.withLock { $0 = "new-token" }
        await sender.release()
        await pass.value

        XCTAssertEqual(store.entries.map(\.token), ["old-token"])
        XCTAssertEqual(store.entries.first?.attempts, 2)
        XCTAssertEqual(store.entries.first?.notBefore, clock.now.addingTimeInterval(60))
    }

    func testConcurrentPassesSendEachBearerOnce() async throws {
        let clock = TestLogoutClock()
        let store = MemoryPendingLogoutStore([.init(origin: origin, token: "old-token", attempts: 1, notBefore: clock.now)])
        let sender = LogoutSender()
        await sender.holdNext()
        let queue = makeQueue(store: store, clock: clock, sender: sender)

        let first = Task { await queue.retryDue() }
        try await waitUntil("the held retry") { await sender.isHeld }
        let second = Task { await queue.retryDue() }
        await queue.revoke(token: "old-token", origin: origin)
        await sender.release()
        await first.value
        await second.value

        let sent = await sender.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(store.entries.isEmpty)
    }

    // MARK: - Keychain store

    func testKeychainStoreRoundTripsDeviceOnlyEntries() throws {
        let keychain = RecordingPendingLogoutKeychain()
        let store = KeychainPendingLogoutStore(keychain: keychain)
        let entries = [
            PendingLogout(origin: otherOrigin, token: "old-token", attempts: 2,
                          notBefore: Date(timeIntervalSince1970: 1_800_000_060)),
            PendingLogout(origin: origin, token: "older-token", attempts: 0,
                          notBefore: Date(timeIntervalSince1970: 1_800_000_000)),
        ]
        XCTAssertEqual(try store.load(), [])

        try store.save(entries)
        try store.save(entries)
        XCTAssertEqual(try store.load(), entries)

        let policy = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        XCTAssertEqual(keychain.addedAccessibility, [policy])
        XCTAssertEqual(keychain.updatedAccessibility, [policy, policy])
        XCTAssertEqual(Set(keychain.services), [KeychainPendingLogoutStore.service])
        XCTAssertEqual(KeychainPendingLogoutStore.service, "ie.klatt.vesta.logout-queue")

        try store.save([])
        XCTAssertEqual(try store.load(), [])
    }

    func testKeychainStoreReportsALockedKeychain() {
        let keychain = RecordingPendingLogoutKeychain()
        keychain.status = errSecInteractionNotAllowed
        let store = KeychainPendingLogoutStore(keychain: keychain)
        XCTAssertThrowsError(try store.load()) { XCTAssertEqual($0 as? SessionKeychainError, .locked) }
        XCTAssertThrowsError(try store.save([.init(origin: origin, token: "old-token", attempts: 0, notBefore: .distantPast)])) {
            XCTAssertEqual($0 as? SessionKeychainError, .locked)
        }
    }

    // MARK: - AppState

    @MainActor
    private struct AppFixture {
        let keychain = TestSessionKeychain()
        let sessions: CredentialSessionStore
        let mock = MockHestiaAPI()
        let pending: MemoryPendingLogoutStore
        let clock = TestLogoutClock()
        let app: AppState

        init(pending entries: [PendingLogout] = []) {
            sessions = CredentialSessionStore(
                backendURLStore: BackendURLStore(userDefaults: UserDefaults(suiteName: "LogoutRetryQueueTests.\(UUID())")!),
                keychain: keychain
            )
            pending = MemoryPendingLogoutStore(entries)
            let (mock, sessions, clock) = (mock, sessions, clock)
            let queue = LogoutRetryQueue(
                store: pending, send: { await mock.remoteLogout(token: $0, origin: $1) },
                isLive: { sessions.currentSnapshot()?.token == $0 }, now: { clock.now }
            )
            app = AppState(api: mock, receiptPairing: ReceiptPairing(store: MemoryDeviceTokenStore()),
                           sessionStore: sessions, logoutQueue: queue, events: { _ in AsyncStream { $0.finish() } })
        }
    }

    @MainActor
    func testSignOutQueuesA503AndForegroundRetriesIt() async throws {
        let fixture = AppFixture()
        try fixture.sessions.commitAuthoritative(origin: otherOrigin, actor: "u", token: "old-token")
        await fixture.mock.setLogoutOutcomes([.retry, .revoked])

        let signedOut = await fixture.app.signOut()
        XCTAssertTrue(signedOut, "a 503 never blocks the local sign-out")
        XCTAssertEqual(fixture.app.phase, .needsAuth)
        XCTAssertNil(fixture.sessions.currentSnapshot())
        XCTAssertEqual(fixture.pending.entries.map(\.token), ["old-token"])

        fixture.clock.advance(30)
        fixture.app.enterForeground()
        try await waitUntil("the retried logout") { fixture.pending.entries.isEmpty }

        let credentials = await fixture.mock.logoutCredentials
        XCTAssertEqual(credentials, Array(repeating: BoundSession(origin: otherOrigin, actor: nil, token: "old-token"),
                                          count: 2))
    }

    @MainActor
    func testSignInWhileARetryIsInFlightKeepsTheNewSession() async throws {
        let fixture = AppFixture(pending: [.init(origin: origin, token: "old-token", attempts: 1, notBefore: .distantPast)])
        await fixture.mock.setHoldLogout()

        let retry = try XCTUnwrap(fixture.app.retryPendingLogouts())
        try await waitUntil("the held retry") { await fixture.mock.isLogoutHeld }

        // The mock's login answers with the bearer "t". Signing in commits it while the old logout is held.
        await fixture.app.login(user: "u", password: "synthetic-password")
        XCTAssertEqual(fixture.sessions.currentSnapshot()?.token, "t")

        await fixture.mock.releaseLogout()
        await retry.value
        try await waitUntil("the queue to settle") { fixture.pending.entries.isEmpty }

        let credentials = await fixture.mock.logoutCredentials
        XCTAssertEqual(credentials, [BoundSession(origin: origin, actor: nil, token: "old-token")],
                       "only the queued old bearer is logged out")
        XCTAssertEqual(fixture.sessions.currentSnapshot()?.token, "t")
        XCTAssertNotEqual(fixture.app.phase, .needsAuth)
    }

    @MainActor
    func testSignInDropsAQueuedBearerTheNewSessionUses() async throws {
        // The mock's login answers with the bearer "t", which is also queued.
        let fixture = AppFixture(pending: [.init(origin: origin, token: "t", attempts: 1, notBefore: .distantPast)])

        await fixture.app.login(user: "u", password: "synthetic-password")
        try await waitUntil("the queue to settle") { fixture.pending.entries.isEmpty }

        let logouts = await fixture.mock.count(.logout)
        XCTAssertEqual(logouts, 0)
        XCTAssertEqual(fixture.sessions.currentSnapshot()?.token, "t")
    }
}
