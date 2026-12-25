import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization
import XCTest
@testable import Vesta

private enum AlarmFixture {
    static let origin = URL(string: "https://hestia.example")!
    static let otherOrigin = URL(string: "https://hestia.example:8443")!
    static let sessionToken = "v2.alarm.session"
    static let target = AlarmSessionTarget(origin: origin, token: sessionToken)
    static let installID = "0b3c6a52-9d1e-4f7a-8c2b-5e6f7a8b9c0d"
    static let registrationID = "b28483cf-991d-4ed1-9ae3-e2af9e22fe9c"
    static let apnsToken = Data(repeating: 0xab, count: 32)
    static let apnsHex = String(repeating: "ab", count: 32)
    static let otherToken = Data(repeating: 0x0c, count: 32)
    static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!

    static let unknownServerFeatures = ServerFeatures(
        authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false
    )
    static let olderServerFeatures = ServerFeatures(
        authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false, supportsAlarmMemberAccess: false
    )
    static let memberAccessFeatures = ServerFeatures(
        authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false, supportsAlarmMemberAccess: true
    )

    static func capabilities(view: Bool, control: Bool = false, ioc: Bool = false, manager: Bool = true,
                             presence: Bool = false, user: String = "owner") -> Capabilities {
        var installation: Set<Permission> = []
        if view { installation.insert(.alarmView) }
        if control { installation.insert(.alarmControl) }
        if manager { installation.insert(.systemManageUsers) }
        if ioc { installation.insert(.iocView) }
        if presence { installation.insert(.presenceReport) }
        return Capabilities(user: user, installation: installation)
    }

    static let statusJSON = """
    {"mode":"auto","mode_set_by":"owner","mode_set_at":1765000000.5,"effective_armed":false,
     "household":"occupied","members":[{"username":"owner","presence":"home"}],"last_event":null}
    """
    static let legacyFeaturesJSON = #"{"auth_contract":2,"features":["capabilities"],"qr_origin":null}"#
    static let modernFeaturesJSON = """
    {"auth_contract":2,"features":["capabilities"],"qr_origin":null,"receipt_device_transaction_search":false,
     "receipt_device_evidence":false,"receipt_device_group_detail":false,"budget_delegated_read":false,
     "budget_native_edit":false}
    """

    static func event(_ id: String, acked: Bool = false, state: AlarmEventState = .fired,
                      occurredAt: Double = 1_765_000_100, fireAt: Double? = 1_765_000_130) -> AlarmEventRecordWire {
        AlarmEventRecordWire(id: id, node: 7, kind: .door, occurredAt: occurredAt, state: state,
                             ackedBy: acked ? "owner" : nil, ackedAt: acked ? 1_765_000_200 : nil,
                             fireAt: state == .fired ? fireAt : nil)
    }

    static func status(mode: AlarmMode = .auto, lastEvent: AlarmEventRecordWire? = nil,
                       members: [AlarmMemberPresenceWire] = [.init(username: "owner", presence: .home)],
                       idle: AlarmIdleReason? = nil, uncounted: [AlarmUncountedMemberWire]? = nil) -> AlarmStatusWire {
        AlarmStatusWire(mode: mode, modeSetBy: "owner", modeSetAt: 1_765_000_000, effectiveArmed: mode == .armed,
                        household: .occupied, members: members, lastEvent: lastEvent,
                        autoIdleReason: idle, uncountedMembers: uncounted)
    }

    /// One member for every reason why Auto doesn't count somebody.
    static let uncounted: [AlarmUncountedMemberWire] = [
        .init(username: "gone", status: .missing), .init(username: "kept", status: .held),
        .init(username: "excused", status: .leftOut), .init(username: "phoneless", status: .neverCounted),
        .init(username: "future", status: .unknown),
    ]
}

/// One ordered log across the API stub and the notification seam.
private final class CallLog: Sendable {
    private let entries = Mutex<[String]>([])
    func append(_ entry: String) { entries.withLock { $0.append(entry) } }
    var all: [String] { entries.withLock { $0 } }
    func count(_ prefix: String) -> Int { all.filter { $0.hasPrefix(prefix) }.count }
}

private final class Locked<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<R>(_ body: (inout Value) -> R) -> R { value.withLock { body(&$0) } }
}

private actor Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var armed = false
    var isWaiting: Bool { continuation != nil }
    func arm() { armed = true }
    func passIfArmed() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private struct HeldRevocationAPI: DevicePairingAPI {
    let gate = Gate()
    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws { await gate.passIfArmed() }
}

/// A sleep that ends on `tick()` or cancellation.
private final class PollClock: Sendable {
    private let recorded = Locked<[Duration]>([])
    private let ticks: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    init() { (ticks, continuation) = AsyncStream.makeStream(of: Void.self) }
    var sleeps: [Duration] { recorded.withLock { $0 } }
    func tick() { continuation.yield() }
    @Sendable func sleep(_ duration: Duration) async throws {
        recorded.withLock { $0.append(duration) }
        for await _ in ticks { return }
        throw CancellationError()
    }
}

private actor AlarmAPIStub: AlarmAPI, AlarmPushAPI, AlarmDevicesAPI {
    let log: CallLog
    var statusResult: Result<AlarmStatusWire, AlarmAPIError> = .success(AlarmFixture.status())
    var pages: [String?: AlarmEventsPageWire] = [nil: .init(events: [AlarmFixture.event("e1")], nextCursor: nil)]
    var modeError: AlarmAPIError?
    var ackError: AlarmAPIError?
    var registerError: AlarmAPIError?
    var modernPushError: AlarmAPIError?
    var modernDeleteError: AlarmAPIError?
    var ackAllError: AlarmAPIError?
    var leaveOutError: AlarmAPIError?
    var autoArms = false
    var acknowledgedCount = 1
    private(set) var registrations: [(AlarmPushRegistration, AlarmSessionTarget)] = []
    private(set) var unregistrations: [(String, AlarmSessionTarget)] = []
    private(set) var deletedRegistrationIDs: [String?] = []
    private(set) var liveRegistration: AlarmPushBinding.Confirmation?
    private(set) var statusLoads = 0
    let modeGate = Gate()
    let ackGate = Gate()
    let deleteGate = Gate()
    let registerGate = Gate()
    let ackAllGate = Gate()
    let leaveOutGate = Gate()
    let statusGate = Gate()
    let eventsGate = Gate()
    private var gatedCursor: String?
    private var pageErrors: [String: AlarmAPIError] = [:]
    var deleteError: AlarmAPIError?
    func holdEvents(at cursor: String) async {
        gatedCursor = cursor
        await eventsGate.arm()
    }
    func setPageError(_ error: AlarmAPIError?, cursor: String) { pageErrors[cursor] = error }
    func setDeleteError(_ error: AlarmAPIError?) { deleteError = error }

    init(log: CallLog) { self.log = log }

    func setStatus(_ result: Result<AlarmStatusWire, AlarmAPIError>) { statusResult = result }
    func setPage(_ page: AlarmEventsPageWire, cursor: String?) { pages[cursor] = page }
    func setModeError(_ error: AlarmAPIError?) { modeError = error }
    func setAckError(_ error: AlarmAPIError?) { ackError = error }
    func setRegisterError(_ error: AlarmAPIError?) { registerError = error }
    func setLiveRegistration(_ registration: AlarmPushBinding.Confirmation) { liveRegistration = registration }
    func setModernPushError(_ error: AlarmAPIError?) { modernPushError = error }
    func setModernDeleteError(_ error: AlarmAPIError?) { modernDeleteError = error }
    func setAckAllError(_ error: AlarmAPIError?) { ackAllError = error }
    func setLeaveOutError(_ error: AlarmAPIError?) { leaveOutError = error }
    func setAutoArms(_ arms: Bool) { autoArms = arms }
    func setAcknowledgedCount(_ count: Int) { acknowledgedCount = count }

    func alarmStatus(at target: AlarmSessionTarget) async throws -> AlarmStatusWire {
        statusLoads += 1
        log.append("GET status")
        let result = statusResult
        await statusGate.passIfArmed()
        return try result.get()
    }

    func alarmEvents(cursor: String?, limit: Int, at target: AlarmSessionTarget) async throws -> AlarmEventsPageWire {
        log.append("GET events \(cursor ?? "-")")
        if let cursor {
            if cursor == gatedCursor { await eventsGate.passIfArmed() }
            if let error = pageErrors[cursor] { throw error }
        }
        return pages[cursor] ?? .init(events: [], nextCursor: nil)
    }

    func setAlarmMode(_ mode: AlarmSettableMode, at target: AlarmSessionTarget) async throws -> AlarmModeResultWire {
        log.append("PUT mode \(mode.rawValue)")
        await modeGate.passIfArmed()
        if let modeError { throw modeError }
        return .init(ok: true, mode: mode.mode, effectiveArmed: mode == .armed || (mode == .auto && autoArms),
                     household: .occupied)
    }

    func acknowledgeAlarmEvent(id: String, at target: AlarmSessionTarget) async throws -> AlarmEventRecordWire {
        log.append("POST ack \(id)")
        await ackGate.passIfArmed()
        if let ackError { throw ackError }
        // hestia leaves fire_at out of this reply.
        return AlarmFixture.event(id, acked: true, fireAt: nil)
    }

    func alarmDevices(at target: AlarmSessionTarget) async throws -> [AlarmDeviceWire] {
        log.append("GET devices")
        return []
    }

    func unenrollAlarmDevice(id: String, at target: AlarmSessionTarget) async throws -> AlarmDeviceUnenrollResultWire {
        log.append("POST unenroll \(id)")
        return .init(effectiveArmed: false)
    }

    func acknowledgeAllAlarmEvents(through id: String, at target: AlarmSessionTarget) async throws -> Int {
        log.append("POST ack-all \(id)")
        await ackAllGate.passIfArmed()
        if let ackAllError { throw ackAllError }
        return acknowledgedCount
    }

    /// With the last member left out, Auto arms an empty home. Taking that back disarms it.
    func leaveAlarmMemberOut(_ choice: AlarmLeaveOut, at target: AlarmSessionTarget) async throws -> Bool {
        log.append("POST leave-out \(choice.username) \(choice.leftOut)")
        await leaveOutGate.passIfArmed()
        if let leaveOutError { throw leaveOutError }
        return choice.leftOut
    }

    func registerAlarmPush(_ registration: AlarmPushRegistration, at target: AlarmSessionTarget) async throws {
        log.append("POST push \(registration.token)")
        registrations.append((registration, target))
        await registerGate.passIfArmed()
        log.append("POST done")
        if registration.registrationID != nil, let modernPushError { throw modernPushError }
        if let registerError { throw registerError }
        liveRegistration = registration.registrationID.map { .scoped($0) } ?? .legacy
    }

    func unregisterAlarmPush(installID: String, registrationID: String?, at target: AlarmSessionTarget) async throws {
        log.append("DELETE push \(target.token)")
        unregistrations.append((installID, target))
        deletedRegistrationIDs.append(registrationID)
        await deleteGate.passIfArmed()
        log.append("DELETE done")
        if registrationID != nil, let modernDeleteError { throw modernDeleteError }
        if let deleteError { throw deleteError }
        if registrationID == nil || registrationID.map({ .scoped($0) }) == liveRegistration { liveRegistration = nil }
    }

    var registeredTokens: [String] { registrations.map(\.0.token) }
}

@MainActor
private final class FakeNotificationSeam: NotificationPermissionRequesting, RemoteNotificationRegistering {
    let log: CallLog
    var granted = true
    private(set) var permissionRequests = 0
    private var holding = false
    private var gate: CheckedContinuation<Void, Never>?

    init(log: CallLog) { self.log = log }

    var isHeld: Bool { gate != nil }
    func hold() { holding = true }
    func release() {
        gate?.resume()
        gate = nil
    }

    func requestAuthorization() async -> Bool {
        permissionRequests += 1
        log.append("permission")
        if holding {
            holding = false
            await withCheckedContinuation { gate = $0 }
        }
        return granted
    }

    func registerForRemoteNotifications() { log.append("register") }
    func unregisterForRemoteNotifications() { log.append("unregister") }
}

// MARK: - Registrar

@MainActor
final class AlarmPushRegistrarTests: XCTestCase {
    private var log: CallLog!
    private var api: AlarmAPIStub!
    private var seam: FakeNotificationSeam!
    private var store: MemoryAlarmPushStore!
    private var currentTarget: AlarmSessionTarget? = AlarmFixture.target
    private var allowed = true

    override func setUp() async throws {
        log = CallLog()
        api = AlarmAPIStub(log: log)
        seam = FakeNotificationSeam(log: log)
        store = MemoryAlarmPushStore(installID: AlarmFixture.installID)
        currentTarget = AlarmFixture.target
        allowed = true
    }

    private func makeRegistrar() -> AlarmPushRegistrar {
        let registrar = AlarmPushRegistrar(api: api, permission: seam, registering: seam, store: store, environment: .sandbox)
        registrar.target = { [unowned self] in currentTarget }
        registrar.isAllowed = { [unowned self] in allowed }
        return registrar
    }

    private func enableAndRegister(_ registrar: AlarmPushRegistrar) async throws {
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("registered") { await self.api.registeredTokens == [AlarmFixture.apnsHex] }
        try await waitUntil("recorded") { self.store.registeredFingerprint != nil }
    }

    func testPermissionDeniedRegistersNothingAndPostsNothing() async throws {
        seam.granted = false
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        XCTAssertFalse(registrar.isEnabled)
        XCTAssertFalse(store.isEnabled)
        XCTAssertEqual(registrar.notice, .permissionDenied)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        XCTAssertEqual(log.all, ["permission"], "No APNs registration and no POST without permission")
        let tokens = await api.registeredTokens
        XCTAssertEqual(tokens, [])
    }

    func testOptInRegistersAndPostsTheTokenOnceWithTheSessionTarget() async throws {
        let registrar = makeRegistrar()
        try await enableAndRegister(registrar)
        XCTAssertTrue(registrar.isEnabled)
        XCTAssertTrue(store.isEnabled)
        let registrations = await api.registrations
        let registration = try XCTUnwrap(registrations.first)
        let id = try XCTUnwrap(store.registration?.id)
        XCTAssertEqual(registration.0, AlarmPushRegistration(installID: AlarmFixture.installID,
                                                             token: AlarmFixture.apnsHex, environment: .sandbox,
                                                             registrationID: id))
        XCTAssertEqual(registration.1, AlarmFixture.target)

        // The same token again (foreground refresh) is not posted twice.
        registrar.refresh()
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await Task.sleep(for: .milliseconds(20))
        let tokens = await api.registeredTokens
        XCTAssertEqual(tokens, [AlarmFixture.apnsHex])
        XCTAssertEqual(log.count("register"), 2)
    }

    func testAChangedTokenIsPostedAgain() async throws {
        let registrar = makeRegistrar()
        try await enableAndRegister(registrar)
        registrar.didRegister(deviceToken: AlarmFixture.otherToken)
        let other = String(repeating: "0c", count: 32)
        try await waitUntil("re-registered") { await self.api.registeredTokens == [AlarmFixture.apnsHex, other] }
    }

    func testToggleOffUnregistersAndDeletes() async throws {
        let registrar = makeRegistrar()
        try await enableAndRegister(registrar)
        await registrar.setEnabled(false)
        XCTAssertFalse(registrar.isEnabled)
        XCTAssertFalse(store.isEnabled)
        XCTAssertNil(store.registeredFingerprint)
        try await waitUntil("deleted") { self.log.all.last == "DELETE done" }
        let deletes = await api.unregistrations
        XCTAssertEqual(deletes.map(\.0), [AlarmFixture.installID])
        XCTAssertEqual(deletes.map(\.1), [AlarmFixture.target])
        XCTAssertEqual(Array(log.all.suffix(3)), ["unregister", "DELETE push \(AlarmFixture.sessionToken)", "DELETE done"])
        // A late token from iOS is ignored once off.
        registrar.didRegister(deviceToken: AlarmFixture.otherToken)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(log.count("POST push"), 1)
    }

    func testOffDuringAnInFlightPostDeletesOnlyAfterItFinishes() async throws {
        await api.registerGate.arm()
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("post in flight") { await self.api.registerGate.isWaiting }
        let cleanup = try XCTUnwrap(registrar.stop(target: AlarmFixture.target))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(log.all.last, "unregister", "APNs does not wait for the held POST")
        XCTAssertEqual(log.count("DELETE"), 0, "hestia could still commit the POST after a DELETE")
        await api.registerGate.release()
        await cleanup.value
        XCTAssertEqual(Array(log.all.suffix(5)),
                       ["POST done", "DELETE push \(AlarmFixture.sessionToken)", "DELETE done",
                        "DELETE push \(AlarmFixture.sessionToken)", "DELETE done"])
        let liveRegistration = await api.liveRegistration
        XCTAssertNil(liveRegistration)
        XCTAssertNil(store.registeredFingerprint)
    }

    func testReEnableDuringAPendingDeletePostsOnlyAfterItAndStaysRegistered() async throws {
        let registrar = makeRegistrar()
        try await enableAndRegister(registrar)
        await api.deleteGate.arm()
        await registrar.setEnabled(false)
        XCTAssertFalse(registrar.isBusy, "A slow delete does not hold the toggle")
        try await waitUntil("delete in flight") { await self.api.deleteGate.isWaiting }
        await registrar.setEnabled(true)
        XCTAssertTrue(registrar.isEnabled)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(log.count("POST push"), 1)
        await api.deleteGate.release()
        try await waitUntil("registered again") { self.store.registeredFingerprint != nil }
        XCTAssertEqual(Array(log.all.suffix(3)), ["DELETE done", "POST push \(AlarmFixture.apnsHex)", "POST done"])
        XCTAssertEqual(log.all.filter { $0.hasSuffix("register") }, ["register", "unregister", "register"],
                       "A quick off and on ends registered")
        XCTAssertTrue(registrar.isEnabled)
    }

    func testAFailedDeleteStillTurnsPushOffAndUnregisters() async throws {
        await api.setDeleteError(.transient)
        let registrar = makeRegistrar()
        try await enableAndRegister(registrar)
        await registrar.setEnabled(false)
        XCTAssertFalse(registrar.isEnabled)
        XCTAssertFalse(registrar.isBusy)
        XCTAssertNil(store.registeredFingerprint)
        XCTAssertEqual(log.count("unregister"), 1)
        try await waitUntil("delete answered") { self.log.all.last == "DELETE done" }
    }

    func testDoubleTapWhileThePromptIsOpenAsksOnce() async throws {
        seam.hold()
        let registrar = makeRegistrar()
        let first = Task { await registrar.setEnabled(true) }
        try await waitUntil("prompt open") { self.seam.isHeld }
        XCTAssertTrue(registrar.isBusy)
        await registrar.setEnabled(true)
        await registrar.setEnabled(false)
        seam.release()
        await first.value
        XCTAssertEqual(seam.permissionRequests, 1)
        XCTAssertTrue(registrar.isEnabled)
        XCTAssertEqual(log.count("register"), 1)
    }

    func testStopDuringThePromptLeavesItOffAndNotBusy() async throws {
        seam.hold()
        let registrar = makeRegistrar()
        let first = Task { await registrar.setEnabled(true) }
        try await waitUntil("prompt open") { self.seam.isHeld }
        registrar.stop(target: AlarmFixture.target)
        seam.release()
        await first.value
        XCTAssertFalse(registrar.isEnabled)
        XCTAssertFalse(registrar.isBusy)
        XCTAssertEqual(log.count("register"), 0)
    }

    func testARefusedOrUnavailableRegistrationKeepsTheChoiceAndRecovers() async throws {
        for (error, notice) in [(AlarmAPIError.unavailable, AlarmPushRegistrar.Notice.unavailable), (.forbidden, .failed)] {
            currentTarget = AlarmFixture.target
            let registrar = makeRegistrar()
            await api.setRegisterError(nil)
            await registrar.setEnabled(true)
            registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
            try await waitUntil("registered") { self.store.registration?.state == .registered }
            let confirmed = try XCTUnwrap(store.registration?.scopedID)
            let unregistrations = log.count("unregister")

            // A new sign-in sends a new ID.
            currentTarget = AlarmSessionTarget(origin: AlarmFixture.origin, token: "next-session")
            registrar.sessionDidChange()
            await api.setRegisterError(error)
            registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
            try await waitUntil("\(error) shown") { registrar.notice == notice }
            XCTAssertNotEqual(store.registration?.id, confirmed)
            XCTAssertTrue(registrar.isEnabled)
            XCTAssertTrue(store.isEnabled)
            XCTAssertEqual(log.count("unregister"), unregistrations, "The APNs registration stays")
            XCTAssertTrue(registrar.acceptsAlert(registrationID: confirmed, at: AlarmFixture.origin))

            await api.setRegisterError(nil)
            registrar.refresh()
            registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
            try await waitUntil("registered again") { self.store.registration?.state == .registered }
            XCTAssertNil(registrar.notice)
            XCTAssertFalse(registrar.acceptsAlert(registrationID: confirmed, at: AlarmFixture.origin))
            await registrar.setEnabled(false)
            await registrar.joinPendingWrites()?.value
        }
        let deletes = await api.deletedRegistrationIDs
        XCTAssertEqual(deletes.count, 2, "Only switching it off deletes a registration")
    }

    func testSwitchingOffAfterARefusedFirstRegistrationDeletesWhatHestiaMayHold() async throws {
        for error in [AlarmAPIError.unavailable, .forbidden] {
            await api.setRegisterError(error)
            let registrar = makeRegistrar()
            await registrar.setEnabled(true)
            registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
            try await waitUntil("\(error) shown") { registrar.notice != nil }
            XCTAssertTrue(registrar.isEnabled)
            let sent = try XCTUnwrap(store.registration?.scopedID)
            let before = await api.deletedRegistrationIDs.count
            await registrar.setEnabled(false)
            await registrar.joinPendingWrites()?.value
            let deletes = await api.deletedRegistrationIDs
            XCTAssertEqual(Array(deletes.dropFirst(before)), [sent, nil])
            XCTAssertNil(registrar.notice)
            XCTAssertFalse(store.isEnabled)
        }
    }

    func testRepeatedUnavailableRepliesKeepAnOlderUnconfirmedID() async throws {
        await api.setRegisterError(.transient)
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("the reply was lost") { registrar.notice == .failed }
        let lost = try XCTUnwrap(store.registration?.scopedID)

        currentTarget = AlarmSessionTarget(origin: AlarmFixture.origin, token: "next-session")
        registrar.sessionDidChange()
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.setRegisterError(.unavailable)
        for attempt in 1...6 {
            registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
            // Each attempt tries the ID and then the older form.
            try await waitUntil("attempt \(attempt)") { self.log.count("POST done") == 1 + 2 * attempt }
            await registrar.joinPendingWrites()?.value
        }
        XCTAssertEqual(registrar.notice, .unavailable)
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertEqual(store.registration?.retryScoped, true)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: lost, at: AlarmFixture.origin))
        XCTAssertEqual(store.registration?.unconfirmed, [lost], "Rejected IDs must never enter unconfirmed")
        let rejectedID = try XCTUnwrap(store.registration?.id)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: rejectedID, at: AlarmFixture.origin),
                       "An ID rejected with pushRegistrationUnsupported must not be accepted")

        await registrar.setEnabled(false)
        await registrar.joinPendingWrites()?.value
        let deletes = await api.deletedRegistrationIDs
        XCTAssertEqual(deletes, [nil], "Stopping from retryScoped deletes by install ID without sending the rejected ID")
    }

    func testRetryScopedBindingRemainsBackwardCompatibleInJSON() throws {
        let binding = AlarmPushBinding(
            sessionKey: "session-1", id: "id-1", state: .legacyPending,
            origin: AlarmFixture.origin, confirmed: .scoped("confirmed-1"),
            unconfirmed: ["lost-1"], retryScoped: true
        )
        let data = try JSONEncoder().encode(binding)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(raw["state"] as? String, "legacyPending",
                       "Persisted state must remain a legacy-compatible case so older builds keep the binding")
        XCTAssertEqual(raw["retryScoped"] as? Bool, true)

        let roundTripped = try JSONDecoder().decode(AlarmPushBinding.self, from: data)
        XCTAssertEqual(roundTripped, binding)

        var withoutFlag = raw
        withoutFlag.removeValue(forKey: "retryScoped")
        let legacyData = try JSONSerialization.data(withJSONObject: withoutFlag)
        let decodedLegacy = try JSONDecoder().decode(AlarmPushBinding.self, from: legacyData)
        XCTAssertEqual(decodedLegacy.state, .legacyPending)
        XCTAssertNil(decodedLegacy.retryScoped)
        XCTAssertEqual(decodedLegacy.confirmed, .scoped("confirmed-1"))
        XCTAssertEqual(decodedLegacy.unconfirmed, ["lost-1"])
    }

    func testRejectedScopedUploadSupersededBySameAccountReauthDoesNotEnterUnconfirmed() async throws {
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.registerGate.arm()
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("scoped upload held") { await self.api.registerGate.isWaiting }
        let rejectedID = try XCTUnwrap(store.registration?.id)
        XCTAssertEqual(store.registration?.state, .pending)

        // Same-account re-auth supersedes the in-flight upload before pushRegistrationUnsupported arrives.
        currentTarget = AlarmSessionTarget(origin: AlarmFixture.origin, token: "reauth-session")
        registrar.sessionDidChange()
        await api.registerGate.release()
        await registrar.joinPendingWrites()?.value
        XCTAssertEqual(log.count("POST push"), 1, "Superseded upload must not send a legacy fallback")
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: rejectedID, at: AlarmFixture.origin))

        // The new sign-in replaces the binding while failing transiently: rejectedID must never enter unconfirmed.
        await api.setModernPushError(nil)
        await api.setRegisterError(.transient)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("new sign-in upload failed") { self.log.count("POST done") == 2 }
        await registrar.joinPendingWrites()?.value
        XCTAssertNil(store.registration?.unconfirmed)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: rejectedID, at: AlarmFixture.origin))
    }

    func testTemporarilyDisallowedRejectedScopedUploadRetriesScopedOnceAllowedAgain() async throws {
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.registerGate.arm()
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("scoped upload held") { await self.api.registerGate.isWaiting }
        let rejectedID = try XCTUnwrap(store.registration?.id)

        // A capability refresh temporarily disallows uploads without changing the sign-in.
        allowed = false
        await api.registerGate.release()
        await registrar.joinPendingWrites()?.value
        XCTAssertEqual(log.count("POST push"), 1, "Disallowed upload must not send a legacy fallback")
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertEqual(store.registration?.retryScoped, true)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: rejectedID, at: AlarmFixture.origin))

        // Once access returns and hestia supports scoped push again, the same session retries scoped (not legacy).
        allowed = true
        await api.setModernPushError(nil)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("scoped upload succeeds after access returns") {
            self.store.registration?.state == .registered
        }
        await registrar.joinPendingWrites()?.value
        let registrations = await api.registrations
        XCTAssertEqual(registrations.last?.0.registrationID, rejectedID)
        XCTAssertNil(store.registration?.retryScoped)
        XCTAssertNil(store.registration?.unconfirmed)
    }

    func testNewSignInAfterFailedLegacyFallbackKeepsLostScopedIDInUnconfirmed() async throws {
        await api.setRegisterError(.transient)
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("first scoped reply lost") { registrar.notice == .failed }
        let lostID = try XCTUnwrap(store.registration?.scopedID)

        // Same session retries during a rollback: scoped gets pushRegistrationUnsupported (moves lostID to unconfirmed
        // and transitions state to .legacyPending), then legacy fails transiently.
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.setRegisterError(.transient)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("legacy fallback failed") { self.log.count("POST done") == 3 }
        await registrar.joinPendingWrites()?.value
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertEqual(store.registration?.unconfirmed, [lostID])

        // A new sign-in replaces the binding while the upload still fails: lostID must remain accepted.
        currentTarget = AlarmSessionTarget(origin: AlarmFixture.origin, token: "newer-session")
        registrar.sessionDidChange()
        await api.setModernPushError(nil)
        await api.setRegisterError(.transient)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("new sign-in upload failed") { self.log.count("POST done") == 4 }
        await registrar.joinPendingWrites()?.value
        XCTAssertTrue(registrar.acceptsAlert(registrationID: lostID, at: AlarmFixture.origin),
                      "Replacing a legacyPending binding must not drop its own unconfirmed ID")
        XCTAssertEqual(store.registration?.unconfirmed, [lostID])
    }

    func testAServerWithoutAnyPushGetsAnIDAgainAfterItsUpgrade() async throws {
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.setRegisterError(.unavailable)
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("unavailable shown") { registrar.notice == .unavailable }

        await api.setModernPushError(nil)
        await api.setRegisterError(nil)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("registered with an ID") { self.store.registration?.state == .registered }
        let registrations = await api.registrations
        XCTAssertNotNil(registrations.last?.0.registrationID)
    }

    func testTransientFailureKeepsTheIntentAndRetriesOnTheNextRefresh() async throws {
        await api.setRegisterError(.transient)
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("failed") { registrar.notice == .failed }
        XCTAssertTrue(registrar.isEnabled)
        XCTAssertNil(store.registeredFingerprint)
        await api.setRegisterError(nil)
        registrar.refresh()
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("retried") { self.store.registeredFingerprint != nil }
        XCTAssertNil(registrar.notice)
        XCTAssertEqual(log.count("POST push"), 2)
    }

    func testInvalidTokenAndRegistrationFailureShowANotice() async throws {
        let registrar = makeRegistrar()
        registrar.didFailToRegister()
        XCTAssertNil(registrar.notice, "Ignored while off")
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: Data([1, 2, 3]))
        XCTAssertEqual(registrar.notice, .failed)
        registrar.didFailToRegister()
        XCTAssertEqual(registrar.notice, .failed)
        XCTAssertEqual(log.count("POST push"), 0)
    }

    func testNothingIsSentWithoutAGrantOrSession() async throws {
        allowed = false
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        XCTAssertFalse(registrar.isEnabled)
        XCTAssertEqual(seam.permissionRequests, 0)
        allowed = true
        currentTarget = nil
        await registrar.setEnabled(true)
        XCTAssertEqual(seam.permissionRequests, 0)
    }

    func testAnotherAccountDropsTheIntentWithoutUsingTheOldSession() async throws {
        let registrar = makeRegistrar()
        registrar.bind(account: "https://hestia.example\nowner")
        try await enableAndRegister(registrar)
        registrar.bind(account: "https://hestia.example\nowner")
        XCTAssertTrue(registrar.isEnabled)
        registrar.bind(account: "https://hestia.example\nguest")
        XCTAssertFalse(registrar.isEnabled)
        try await waitUntil("unregistered") { self.log.count("unregister") == 1 }
        let deletes = await api.unregistrations
        XCTAssertEqual(deletes.count, 0)
    }

    func testRelaunchKeepsTheIntentAndBuildEnvironmentIsSandboxInDebug() {
        store.isEnabled = true
        let registrar = makeRegistrar()
        XCTAssertTrue(registrar.isEnabled)
        registrar.refresh()
        XCTAssertEqual(log.all, ["register"])
        XCTAssertEqual(AlarmPushRegistrar.buildEnvironment, .sandbox)
        XCTAssertEqual(AlarmPushRegistrar.Notice.permissionDenied.message.key,
                       "To get alarm notifications, allow notifications for Vesta in iOS Settings.")
        XCTAssertTrue(AlarmPushRegistrar.Notice.permissionDenied.offersOpenSettings)
        XCTAssertFalse(AlarmPushRegistrar.Notice.failed.offersOpenSettings)
        XCTAssertFalse(AlarmPushRegistrar.Notice.unavailable.offersOpenSettings)
        XCTAssertNotEqual(AlarmPushRegistrar.Notice.failed.message.key, AlarmPushRegistrar.Notice.unavailable.message.key)
    }

    func testDefaultsStoreKeepsAStableInstallIDAndNoToken() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.alarmPush.\(UUID())"))
        let store = DefaultsAlarmPushStore(defaults: defaults)
        let id = store.installID
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(id, id.lowercased())
        XCTAssertEqual(store.installID, id)
        store.isEnabled = true
        store.account = "a"
        store.registeredFingerprint = "f"
        XCTAssertTrue(store.isEnabled)
        XCTAssertEqual(store.account, "a")
        XCTAssertEqual(store.registeredFingerprint, "f")
        let oldBinding = #"{"sessionKey":"test-session-hash","id":"\#(AlarmFixture.registrationID)","state":"registered"}"#
        let decoded = try JSONDecoder().decode(AlarmPushBinding.self, from: Data(oldBinding.utf8))
        XCTAssertEqual(decoded.lastConfirmed, .scoped(AlarmFixture.registrationID))
        let binding = AlarmPushBinding(sessionKey: "test-session-hash", id: AlarmFixture.registrationID, state: .pending,
                                       origin: AlarmFixture.origin, confirmed: .legacy, unconfirmed: ["earlier"])
        store.registration = binding
        XCTAssertEqual(DefaultsAlarmPushStore(defaults: defaults).registration, binding)
        store.registration = nil
        XCTAssertNil(DefaultsAlarmPushStore(defaults: defaults).registration)
        let values = defaults.dictionaryRepresentation().values.compactMap { $0 as? String }
        XCTAssertFalse(values.contains(AlarmFixture.apnsHex))
    }

    func testAlertsSwitchToTheNewIDOnlyAfterHestiaConfirmsIt() async throws {
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("initial registration") { self.store.registration?.state == .registered }
        let retired = try XCTUnwrap(store.registration?.id)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: retired, at: AlarmFixture.origin))
        XCTAssertFalse(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))

        currentTarget?.sessionID = UUID()
        registrar.sessionDidChange()
        XCTAssertTrue(registrar.acceptsAlert(registrationID: retired, at: AlarmFixture.origin))
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("new registration") { self.store.registration?.state == .registered && self.store.registration?.id != retired }
        let current = try XCTUnwrap(store.registration?.id)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: current, at: AlarmFixture.origin))
        XCTAssertFalse(registrar.acceptsAlert(registrationID: current, at: AlarmFixture.otherOrigin))
        XCTAssertFalse(registrar.acceptsAlert(registrationID: retired, at: AlarmFixture.origin))

        let removal = registrar.stop(target: currentTarget)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: current, at: AlarmFixture.origin))
        await removal?.value
        let ids = await api.deletedRegistrationIDs
        XCTAssertEqual(ids, [current])
    }

    func testUnconfirmedIDsFromEarlierSignInsStayAcceptedUntilAnUploadIsConfirmed() async throws {
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        await api.setRegisterError(.transient)
        var sent: [String] = []
        for _ in 0..<3 {
            currentTarget?.sessionID = UUID()
            registrar.sessionDidChange()
            registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
            let attempts = sent.count + 1
            try await waitUntil("upload \(attempts) sent") { await self.api.registrations.count == attempts }
            await registrar.joinPendingWrites()?.value
            sent.append(try XCTUnwrap(store.registration?.id))
        }
        XCTAssertEqual(Set(sent).count, 3)
        // hestia may have stored any of them before its reply was lost.
        for id in sent {
            XCTAssertTrue(registrar.acceptsAlert(registrationID: id, at: AlarmFixture.origin))
            XCTAssertFalse(registrar.acceptsAlert(registrationID: id, at: AlarmFixture.otherOrigin))
        }
        XCTAssertFalse(registrar.acceptsAlert(registrationID: AlarmFixture.registrationID, at: AlarmFixture.origin))
        XCTAssertFalse(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))

        await api.setRegisterError(nil)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("confirmed") { self.store.registration?.state == .registered }
        XCTAssertNil(store.registration?.unconfirmed)
        XCTAssertEqual(store.registration?.id, sent.last)
        XCTAssertEqual(sent.map { registrar.acceptsAlert(registrationID: $0, at: AlarmFixture.origin) }, [false, false, true])
    }

    func testUnconfirmedIDsAreBoundedAndEndWithTheOptInOrTheServer() async throws {
        let ids = (0..<5).map { "id-\($0)" }
        var binding = AlarmPushBinding(sessionKey: "earlier", id: ids[4], state: .pending, origin: AlarmFixture.origin,
                                       unconfirmed: Array(ids[0..<4]))
        XCTAssertEqual(binding.unconfirmedForReplacement, Array(ids[1...4]))
        binding.state = .registered
        binding.unconfirmed = nil
        XCTAssertNil(binding.unconfirmedForReplacement)

        binding = AlarmPushBinding(sessionKey: "earlier", id: ids[1], state: .pending, origin: AlarmFixture.origin,
                                   unconfirmed: [ids[0]])
        store.isEnabled = true
        store.registration = binding
        await api.setRegisterError(.transient)
        let registrar = makeRegistrar()
        XCTAssertTrue(registrar.acceptsAlert(registrationID: ids[0], at: AlarmFixture.origin))
        currentTarget = AlarmSessionTarget(origin: AlarmFixture.otherOrigin, token: "other-session")
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("upload to the other server failed") { registrar.notice == .failed }
        XCTAssertNil(store.registration?.unconfirmed)

        store.registration = binding
        await registrar.setEnabled(false)
        XCTAssertNil(store.registration)
        await registrar.joinPendingWrites()?.value

        registrar.bind(account: "first")
        await registrar.setEnabled(true)
        store.registration = binding
        registrar.bind(account: "first")
        XCTAssertEqual(store.registration, binding)
        registrar.bind(account: "second")
        XCTAssertNil(store.registration, "Another account never inherits them")
    }

    func testFallbackToLegacyKeepsAnIDWhoseEarlierReplyWasLost() async throws {
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        await api.setRegisterError(.transient)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        await registrar.joinPendingWrites()?.value
        let uncertain = try XCTUnwrap(store.registration?.scopedID)

        // The server was rolled back, and the legacy upload fails too.
        await api.setModernPushError(.pushRegistrationUnsupported)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        await registrar.joinPendingWrites()?.value
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: uncertain, at: AlarmFixture.origin))

        await api.setRegisterError(nil)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        await registrar.joinPendingWrites()?.value
        XCTAssertEqual(store.registration?.state, .legacy)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: uncertain, at: AlarmFixture.origin))
        XCTAssertTrue(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))
    }

    func testFallbackToLegacyDropsAnIDThatWasOnlyEverRejected() async throws {
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.setRegisterError(.transient)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        await registrar.joinPendingWrites()?.value
        let sent = await api.registrations.map(\.0.registrationID)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertNil(store.registration?.unconfirmed)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: try XCTUnwrap(sent.first ?? nil), at: AlarmFixture.origin))
    }

    func testPushFallsBackToLegacyAfterExplicitVersionRejection() async throws {
        let registrar = makeRegistrar()
        await api.setModernPushError(.pushRegistrationUnsupported)
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("legacy registration") { self.store.registration?.state == .legacy }
        let requests = await api.registrations
        XCTAssertEqual(requests.count, 2)
        XCTAssertNotNil(requests.first?.0.registrationID)
        XCTAssertNil(requests.last?.0.registrationID)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))
        XCTAssertFalse(registrar.acceptsAlert(registrationID: AlarmFixture.registrationID, at: AlarmFixture.origin))
        await registrar.stop(target: currentTarget)?.value
        let ids = await api.deletedRegistrationIDs
        XCTAssertEqual(ids, [nil])
    }

    func testOptOutAfterFailedScopedUploadDeletesTheUnreplacedLegacyRegistration() async throws {
        store.isEnabled = true
        store.registeredFingerprint = "legacy-fingerprint"
        await api.setLiveRegistration(.legacy)
        await api.setRegisterError(.transient)
        let registrar = makeRegistrar()
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("scoped upload failed") { registrar.notice == .failed }
        let pending = try XCTUnwrap(store.registration?.id)
        XCTAssertEqual(store.registration?.state, .pending)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))
        XCTAssertTrue(registrar.acceptsAlert(registrationID: pending, at: AlarmFixture.origin),
                      "hestia may have stored it before the reply was lost")
        XCTAssertFalse(registrar.acceptsAlert(registrationID: pending, at: AlarmFixture.otherOrigin))

        await registrar.setEnabled(false)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: pending, at: AlarmFixture.origin))
        await registrar.joinPendingWrites()?.value
        let deletes = await api.deletedRegistrationIDs
        let liveRegistration = await api.liveRegistration
        XCTAssertEqual(deletes, [pending, nil])
        XCTAssertNil(liveRegistration)
        XCTAssertFalse(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))
    }

    func testLegacyPendingStillAcceptsTheLastConfirmedLegacyRegistration() async throws {
        await api.setModernPushError(.pushRegistrationUnsupported)
        let registrar = makeRegistrar()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("legacy registration confirmed") { self.store.registration?.state == .legacy }
        await api.setRegisterError(.transient)
        registrar.didRegister(deviceToken: AlarmFixture.otherToken)
        try await waitUntil("legacy upload failed") { registrar.notice == .failed }
        XCTAssertEqual(store.registration?.state, .legacyPending)
        XCTAssertTrue(registrar.acceptsAlert(registrationID: nil, at: AlarmFixture.origin))
        XCTAssertFalse(registrar.acceptsAlert(registrationID: AlarmFixture.registrationID, at: AlarmFixture.origin))
    }

    func testLateVersionRejectionDoesNotSendLegacyPostAfterStop() async throws {
        let registrar = makeRegistrar()
        await api.setModernPushError(.pushRegistrationUnsupported)
        await api.registerGate.arm()
        await registrar.setEnabled(true)
        registrar.didRegister(deviceToken: AlarmFixture.apnsToken)
        try await waitUntil("held versioned registration") { await self.api.registerGate.isWaiting }
        let removal = registrar.stop(target: currentTarget)
        await api.registerGate.release()
        await removal?.value
        let registrations = await api.registrations
        XCTAssertEqual(registrations.count, 1)
        XCTAssertNil(store.registration)
        XCTAssertNil(registrar.notice)
    }

    func testScopedDeleteFallsBackAfterServerRollback() async throws {
        let registrar = makeRegistrar()
        try await enableAndRegister(registrar)
        let id = try XCTUnwrap(store.registration?.id)
        await api.setModernDeleteError(.pushRegistrationUnsupported)
        await registrar.stop(target: currentTarget)?.value
        let ids = await api.deletedRegistrationIDs
        XCTAssertEqual(ids, [id, nil])
    }

    func testInboxQueuesUntilAttached() {
        let inbox = AlarmPushInbox()
        inbox.post(.opened(registrationID: AlarmFixture.registrationID))
        inbox.post(.registered(AlarmFixture.apnsToken))
        var received: [AlarmPushInbox.Event] = []
        inbox.attach { received.append($0); return true }
        XCTAssertTrue(inbox.post(.received(registrationID: AlarmFixture.registrationID)))
        XCTAssertEqual(received, [.opened(registrationID: AlarmFixture.registrationID),
                                  .registered(AlarmFixture.apnsToken),
                                  .received(registrationID: AlarmFixture.registrationID)])
        let inert = InertNotificationSeam()
        inert.registerForRemoteNotifications()
        inert.unregisterForRemoteNotifications()
    }
}

// MARK: - Store

@MainActor
final class AlarmStoreTests: XCTestCase {
    private var log: CallLog!
    private var api: AlarmAPIStub!
    private var control = true
    private var current = true
    private var forbidden = 0
    private var unauthorized = 0
    private var accessRevision = 0
    private var supportsMemberContract = false
    private var manages = true

    override func setUp() async throws {
        log = CallLog()
        api = AlarmAPIStub(log: log)
        control = true
        manages = true
        current = true
        forbidden = 0
        unauthorized = 0
        accessRevision = 0
        supportsMemberContract = false
    }

    private func makeStore(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) -> AlarmStore {
        AlarmStore(api: api, target: AlarmFixture.target, pageSize: 2,
                   canControl: { [unowned self] in control }, isCurrent: { [unowned self] in current },
                   sleep: sleep,
                   onForbidden: { [unowned self] in forbidden += 1 }, onUnauthorized: { [unowned self] in unauthorized += 1 },
                   supportsMemberContract: { [unowned self] in supportsMemberContract },
                   controlGeneration: { [unowned self] in accessRevision })
    }

    /// A screen whose user may also manage presence devices and members.
    private func makeManagerStore() async -> AlarmStore {
        let devices = AlarmDevicesStore(api: api, target: AlarmFixture.target,
                                        canManage: { [unowned self] in control && manages })
        let store = AlarmStore(api: api, target: AlarmFixture.target, pageSize: 2,
                               canControl: { [unowned self] in control }, isCurrent: { [unowned self] in current },
                               onForbidden: { [unowned self] in forbidden += 1 },
                               onUnauthorized: { [unowned self] in unauthorized += 1 }, devices: devices)
        await api.setStatus(.success(AlarmFixture.status(uncounted: AlarmFixture.uncounted)))
        await store.load()
        return store
    }

    func testAckAllRequiresNegotiationControlAndAnUnacknowledgedFire() async {
        let store = makeStore()
        await store.load()
        XCTAssertFalse(store.canAcknowledgeAll)
        supportsMemberContract = true
        control = false
        await store.load()
        XCTAssertFalse(store.canAcknowledgeAll)
        control = true
        await api.setPage(.init(events: [AlarmFixture.event("pending", state: .pending),
                                         AlarmFixture.event("acked", acked: true)], nextCursor: nil), cursor: nil)
        await store.load()
        XCTAssertFalse(store.canAcknowledgeAll)
        await api.setPage(.init(events: [AlarmFixture.event("fired")], nextCursor: nil), cursor: nil)
        await store.load()
        XCTAssertTrue(store.canAcknowledgeAll)
    }

    func testAckAllIsOfferedOnlyWhenHestiaCanAcknowledgeSomething() async {
        supportsMemberContract = true
        let acked = AlarmFixture.event("new", acked: true, occurredAt: 30, fireAt: 40)
        let undated = AlarmFixture.event("new", acked: true, occurredAt: 30, fireAt: nil)
        let cases: [(String, [AlarmEventRecordWire], String?, Bool)] = [
            ("fired no later than the boundary", [acked, AlarmFixture.event("old", occurredAt: 20, fireAt: 40)], nil, true),
            ("fired after the boundary", [acked, AlarmFixture.event("old", occurredAt: 20, fireAt: 41)], nil, false),
            ("no fire time", [acked, AlarmFixture.event("old", occurredAt: 20, fireAt: nil)], nil, false),
            ("an undated boundary covers only itself", [undated, AlarmFixture.event("old", occurredAt: 20, fireAt: 25)], "more", false),
            ("the boundary itself", [AlarmFixture.event("new", occurredAt: 30, fireAt: nil)], nil, true),
            ("eligible events may be on another page", [acked, AlarmFixture.event("old", occurredAt: 20, fireAt: 41)], "more", true),
        ]
        for (name, events, cursor, offered) in cases {
            await api.setPage(.init(events: events, nextCursor: cursor), cursor: nil)
            let store = makeStore()
            await store.load()
            XCTAssertEqual(store.canAcknowledgeAll, offered, name)
            store.requestAcknowledgeAll()
            XCTAssertEqual(store.pendingAckAll != nil, offered, name)
        }
    }

    func testAnsweredAckAllIsWithdrawnUntilANewerFire() async {
        for acknowledged in [0, 1] { await assertAnsweredAckAllIsWithdrawn(acknowledged: acknowledged) }
    }

    private func assertAnsweredAckAllIsWithdrawn(acknowledged: Int) async {
        supportsMemberContract = true
        let sentBefore = log.count("POST ack-all")
        let acked = AlarmFixture.event("new", acked: true, occurredAt: 30, fireAt: 40)
        let late = AlarmFixture.event("old", occurredAt: 20, fireAt: 41)
        await api.setPage(.init(events: [acked, late], nextCursor: "more"), cursor: nil)
        await api.setAcknowledgedCount(acknowledged)
        let store = makeStore()
        await store.load()
        store.requestAcknowledgeAll()
        await store.confirmAcknowledgeAll()?.value

        XCTAssertEqual(log.count("POST ack-all"), sentBefore + 1)
        XCTAssertFalse(store.canAcknowledgeAll, "\(acknowledged)")
        XCTAssertNil(store.ackAllNotice)
        XCTAssertEqual(store.events.filter(\.canAcknowledge).map(\.id), ["old"], "Each event can still be acknowledged")

        await api.setPage(.init(events: [AlarmFixture.event("newer", occurredAt: 50, fireAt: 55), acked, late],
                                nextCursor: "more"), cursor: nil)
        await store.refreshLive()
        XCTAssertTrue(store.canAcknowledgeAll)
    }

    func testAcknowledgingTheNewestFireKeepsItsFireTimeForTheRest() async throws {
        supportsMemberContract = true
        await api.setPage(.init(events: [AlarmFixture.event("e2"), AlarmFixture.event("e1")], nextCursor: nil), cursor: nil)
        let store = makeStore()
        await store.load()
        await store.acknowledge(try XCTUnwrap(store.events.first))
        XCTAssertEqual(store.events.filter(\.canAcknowledge).map(\.id), ["e1"])
        XCTAssertTrue(store.canAcknowledgeAll)
    }

    func testAckAllCapturesFiredBoundaryIsSingleFlightAndReloads() async throws {
        supportsMemberContract = true
        await api.setPage(.init(events: [AlarmFixture.event("e3", state: .pending), AlarmFixture.event("e2", acked: true),
                                         AlarmFixture.event("e1")], nextCursor: nil), cursor: nil)
        let store = makeStore()
        await store.load()
        store.requestAcknowledgeAll()
        let confirmation = try XCTUnwrap(store.pendingAckAll)
        XCTAssertEqual(confirmation.boundaryID, "e2")
        await api.setPage(.init(events: [AlarmFixture.event("e4"), AlarmFixture.event("e2", acked: true),
                                         AlarmFixture.event("e1")], nextCursor: nil), cursor: nil)
        await store.refreshLive()
        await api.ackAllGate.arm()
        store.cancelAcknowledgeAll()
        let submit = try XCTUnwrap(store.confirmAcknowledgeAll(confirmation))
        try await waitUntil("bulk acknowledgement reached hestia") { await self.api.ackAllGate.isWaiting }
        XCTAssertTrue(store.isAcknowledgingAll)
        XCTAssertNil(store.confirmAcknowledgeAll(confirmation))
        await store.acknowledge(AlarmFixture.event("e1"))
        await api.setPage(.init(events: [AlarmFixture.event("e4"), AlarmFixture.event("e2", acked: true),
                                         AlarmFixture.event("e1", acked: true)], nextCursor: nil), cursor: nil)
        await api.ackAllGate.release()
        await submit.value
        XCTAssertEqual(log.all.filter { $0.hasPrefix("POST") }, ["POST ack-all e2"])
        XCTAssertEqual(store.events.filter(\.canAcknowledge).map(\.id), ["e4"])
        XCTAssertFalse(store.isAcknowledgingAll)
    }

    func testAckAllFallsBackToPerEventAndDoesNotReappearOnRefresh() async throws {
        supportsMemberContract = true
        await api.setAckAllError(.ackAllUnsupported)
        let store = makeStore()
        await store.load()
        store.requestAcknowledgeAll()
        await store.confirmAcknowledgeAll()?.value
        XCTAssertFalse(store.canAcknowledgeAll)
        XCTAssertNil(store.ackAllNotice)
        let event = try XCTUnwrap(store.events.first)
        await store.acknowledge(event)
        XCTAssertTrue(store.events.first?.isAcknowledged == true)
        await store.load()
        XCTAssertFalse(store.canAcknowledgeAll)
        supportsMemberContract = false
        store.memberContractDidChange()
        supportsMemberContract = true
        store.memberContractDidChange()
        XCTAssertTrue(store.canAcknowledgeAll)
    }

    func testEventsKeepPagingAfterRollbackWithCachedBulkSupport() async throws {
        let transport = AlarmTransport()
        let rolledBack = Locked(false)
        transport.routeResponse = { request in
            if request.path == "/api/alarm/status" { return (200, AlarmFixture.statusJSON) }
            if request.method == .post { return (404, "") }
            if request.path?.contains("cursor=next") == true {
                return (200, #"{"events":[{"id":"older","node":7,"kind":"door","occurred_at":0,"state":"fired"}],"next_cursor":null}"#)
            }
            let id = rolledBack.withLock { $0 } ? "rollback" : "modern"
            return (200, #"{"events":[{"id":"\#(id)","node":7,"kind":"door","occurred_at":1,"state":"fired"}],"next_cursor":"next"}"#)
        }
        let store = AlarmStore(api: APIClient(transport: transport), target: AlarmFixture.target, pageSize: 1,
                               canControl: { true }, supportsMemberContract: { true })
        await store.load()
        XCTAssertEqual(store.events.map(\.id), ["modern"])
        rolledBack.withLock { $0 = true }
        await store.refreshLive()
        XCTAssertEqual(store.events.map(\.id), ["rollback"])
        await store.loadMore()
        XCTAssertEqual(store.events.map(\.id), ["rollback", "older"])
        XCTAssertTrue(store.canAcknowledgeAll, "The capability probe is still cached")

        store.requestAcknowledgeAll()
        await store.confirmAcknowledgeAll()?.value
        XCTAssertFalse(store.canAcknowledgeAll)
        XCTAssertEqual(store.events.map(\.id), ["rollback"], "Missing ack-all reloads page one")
        XCTAssertEqual(store.nextCursor, "next")
        XCTAssertNil(store.failure)
        let listReads = transport.records.filter { $0.method == .get && $0.path?.hasPrefix("/api/alarm/events") == true }
        XCTAssertEqual(listReads.count, 4)
        XCTAssertTrue(listReads.allSatisfy { $0.contract == "0.103.0" })
    }

    func testAckAllMapsNoticesAndAuthCallbacks() async {
        supportsMemberContract = true
        let cases: [(AlarmAPIError, AlarmStore.AckAllNotice?)] = [
            (.rejected, .failed), (.transient, .failed), (.conflict, .listChanged), (.notFound, .listChanged),
            (.rateLimited(retryAfter: nil), .rateLimited(seconds: nil)),
            (.forbidden, .refused), (.unauthorized, nil),
        ]
        let store = makeStore()
        await store.load()
        for (error, notice) in cases {
            await api.setAckAllError(error)
            store.requestAcknowledgeAll()
            await store.confirmAcknowledgeAll()?.value
            XCTAssertEqual(store.ackAllNotice, notice)
        }
        XCTAssertEqual(forbidden, 1)
        XCTAssertEqual(unauthorized, 1)
    }

    func testRetryAfterDisablesBulkAckUntilTheDelayEnds() async throws {
        supportsMemberContract = true
        let clock = PollClock()
        let store = makeStore(sleep: clock.sleep)
        await store.load()
        await api.setAckAllError(.rateLimited(retryAfter: 6.5))
        store.requestAcknowledgeAll()
        let confirmation = try XCTUnwrap(store.pendingAckAll)
        await store.confirmAcknowledgeAll()?.value
        XCTAssertEqual(store.ackAllNotice, .rateLimited(seconds: 7))
        XCTAssertFalse(store.canStartAckAll)
        store.requestAcknowledgeAll()
        XCTAssertNil(store.pendingAckAll)
        XCTAssertNil(store.confirmAcknowledgeAll(confirmation))
        XCTAssertEqual(log.count("POST ack-all"), 1)
        try await waitUntil("Retry-After timer armed") { clock.sleeps == [.seconds(7)] }
        clock.tick()
        try await waitUntil("bulk ack available again") { store.canStartAckAll }
    }

    func testLaterFailuresReplaceABulkAckNotice() async throws {
        supportsMemberContract = true
        let store = makeStore()
        await store.load()
        await api.setAckAllError(.notFound)
        store.requestAcknowledgeAll()
        await store.confirmAcknowledgeAll()?.value
        XCTAssertEqual(store.ackAllNotice, .listChanged)
        XCTAssertTrue(store.canAcknowledgeAll, "An expired boundary leaves support available")
        await api.setModeError(.transient)
        await store.setMode(.armed)
        XCTAssertNil(store.ackAllNotice)
        XCTAssertEqual(store.failure, .mode)

        store.requestAcknowledgeAll()
        await store.confirmAcknowledgeAll()?.value
        XCTAssertEqual(store.ackAllNotice, .listChanged)
        await api.setAckError(.transient)
        await store.acknowledge(try XCTUnwrap(store.events.first))
        XCTAssertNil(store.ackAllNotice)
        XCTAssertEqual(store.failure, .acknowledge)
    }

    func testLateBulkRefusalDoesNotAffectRestoredControlGrant() async throws {
        supportsMemberContract = true
        await api.setAckAllError(.forbidden)
        let store = makeStore()
        await store.load()
        store.requestAcknowledgeAll()
        await api.ackAllGate.arm()
        let submit = try XCTUnwrap(store.confirmAcknowledgeAll())
        try await waitUntil("held bulk request") { await self.api.ackAllGate.isWaiting }
        control = false
        accessRevision += 1
        control = true
        accessRevision += 1
        await api.ackAllGate.release()
        await submit.value
        XCTAssertNil(store.ackAllNotice)
        XCTAssertEqual(forbidden, 0)
        XCTAssertFalse(store.isAcknowledgingAll)
    }

    func testLoadShowsStatusAndEventsAndPagesWithTheCursor() async throws {
        await api.setPage(.init(events: [AlarmFixture.event("e1"), AlarmFixture.event("e2")], nextCursor: "c1"), cursor: nil)
        await api.setPage(.init(events: [AlarmFixture.event("e2"), AlarmFixture.event("e3")], nextCursor: nil), cursor: "c1")
        let store = makeStore()
        await store.load()
        XCTAssertEqual(store.status, AlarmFixture.status())
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2"])
        XCTAssertTrue(store.hasMoreEvents)
        XCTAssertFalse(store.isLoading)
        await store.loadMore()
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3"], "A repeated event is not listed twice")
        XCTAssertFalse(store.hasMoreEvents)
        await store.loadMore()
        XCTAssertEqual(log.count("GET events"), 2)
    }

    func testFailuresMapToNoticesAndCallbacks() async throws {
        let store = makeStore()
        await api.setStatus(.failure(.transient))
        await store.load()
        XCTAssertEqual(store.failure, .load)
        await api.setStatus(.failure(.unavailable))
        await store.load()
        XCTAssertEqual(store.failure, .unavailable)
        await api.setStatus(.failure(.rateLimited(retryAfter: 3)))
        await store.load()
        XCTAssertEqual(store.failure, .rateLimited)
        await api.setStatus(.failure(.forbidden))
        await store.load()
        XCTAssertEqual(forbidden, 1)
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertFalse(store.isCleared)
        await api.setStatus(.failure(.unauthorized))
        await store.load()
        XCTAssertEqual(unauthorized, 1)
        await api.setStatus(.success(AlarmFixture.status()))
        store.accessConfirmed()
        try await waitUntil("read again") { store.status != nil }
        XCTAssertNil(store.failure)
        for failure in [AlarmStore.Failure.load, .mode, .acknowledge, .rateLimited, .unavailable, .forbidden, .modeRefused, .acknowledgeRefused] {
            XCTAssertFalse(failure.message.key.isEmpty)
        }
    }

    func testARefusedWriteKeepsTheScreenAndSaysSo() async throws {
        let store = makeStore()
        await store.load()
        await api.setModeError(.forbidden)
        store.requestMode(.armed)
        await store.confirmMode(.armed)?.value
        XCTAssertEqual(store.failure, .modeRefused)
        XCTAssertEqual(store.failure?.message.key, "The server refused the change.")
        XCTAssertEqual(forbidden, 1)
        XCTAssertFalse(store.isCleared)
        XCTAssertNil(store.changingMode)
        XCTAssertEqual(store.status, AlarmFixture.status(), "Nothing changed")
        await store.load()
        XCTAssertEqual(store.failure, .modeRefused, "A reload does not hide it")

        await api.setModeError(nil)
        await store.setMode(.armed)
        XCTAssertNil(store.failure)

        await api.setAckError(.forbidden)
        store.requestMode(.disarmed)
        await store.acknowledge(AlarmFixture.event("e1"))
        XCTAssertEqual(store.failure, .acknowledgeRefused)
        XCTAssertNil(store.pendingConfirmation)
        XCTAssertEqual(forbidden, 2)
        XCTAssertTrue(store.acknowledging.isEmpty)
        XCTAssertEqual(store.events.map(\.isAcknowledged), [false])
    }

    func testARefusedPageHidesTheDataUntilAccessIsConfirmedAndReadAgain() async throws {
        await api.setPage(.init(events: [AlarmFixture.event("e1")], nextCursor: "c1"), cursor: nil)
        await api.setPageError(.forbidden, cursor: "c1")
        let store = makeStore()
        await store.load()
        await store.loadMore()
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertNil(store.status)
        XCTAssertEqual(store.events, [])
        XCTAssertFalse(store.hasMoreEvents)
        XCTAssertFalse(store.canControl)
        XCTAssertFalse(store.isLoadingMore)
        XCTAssertEqual(forbidden, 1)

        await store.load()
        XCTAssertNil(store.status, "The grants are not confirmed yet")
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertEqual(forbidden, 2, "Checked again")
        store.accessConfirmed()
        try await waitUntil("read again") { store.status != nil }
        XCTAssertEqual(store.events.map(\.id), ["e1"])
        XCTAssertTrue(store.canControl)
        XCTAssertNil(store.failure)
    }

    func testALastingRefusalIsReadAgainOnlyOnce() async throws {
        let store = makeStore()
        await api.setStatus(.failure(.forbidden))
        await store.load()
        store.accessConfirmed()
        try await waitUntil("refused again") { self.forbidden == 2 }
        store.accessConfirmed()
        try await Task.sleep(for: .milliseconds(50))
        let loads = await api.statusLoads
        XCTAssertEqual(loads, 2, "No loop")
        XCTAssertNil(store.status)

        await api.setStatus(.success(AlarmFixture.status()))
        await store.load()
        XCTAssertNotNil(store.status, "A later read shows it again")
    }

    func testALiveEventDuringARefusedReadIsStillRead() async throws {
        let store = makeStore()
        await api.setStatus(.failure(.forbidden))
        await store.load()
        await api.statusGate.arm()
        store.accessConfirmed()
        try await waitUntil("the retry in flight") { await self.api.statusGate.isWaiting }
        await store.refreshLive()
        await api.statusGate.release()
        try await waitUntil("refused, then read once more") { await self.api.statusLoads == 3 }
        try await settle(store)
        let loads = await api.statusLoads
        XCTAssertEqual(loads, 3, "No loop")
    }

    func testAnAcknowledgementKeepsTheMessageOfARefusedModeChange() async throws {
        let store = makeStore()
        await store.load()
        await api.setModeError(.forbidden)
        await store.setMode(.armed)
        await store.acknowledge(AlarmFixture.event("e1"))
        XCTAssertEqual(log.count("POST ack"), 1)
        XCTAssertEqual(store.failure, .modeRefused)
    }

    func testTheDialogGoesAwayWithTheGrant() async throws {
        let store = makeStore()
        await store.load()
        store.requestMode(.armed)
        XCTAssertTrue(store.isConfirming)
        control = false
        XCTAssertFalse(store.isConfirming)
    }

    func testArmAndDisarmAskForConfirmationAndAutoAppliesAtOnce() async throws {
        let store = makeStore()
        await store.load()
        store.requestMode(.auto)
        XCTAssertNil(store.pendingConfirmation, "Already auto: nothing to do")
        store.requestMode(.armed)
        XCTAssertEqual(store.pendingConfirmation, .armed)
        store.cancelPendingMode()
        XCTAssertNil(store.pendingConfirmation)
        XCTAssertEqual(log.count("PUT mode"), 0)
        store.requestMode(.disarmed)
        await api.setStatus(.success(AlarmFixture.status(mode: .disarmed)))
        await store.confirmMode(.disarmed)?.value
        XCTAssertNil(store.pendingConfirmation)
        XCTAssertEqual(log.count("PUT mode disarmed"), 1)
        XCTAssertEqual(store.status?.mode, .disarmed)
        try await waitUntil("status reloaded") { await self.api.statusLoads >= 2 }
        try await waitUntil("idle") { !store.isLoading }
        store.requestMode(.auto)
        try await waitUntil("auto sent") { self.log.count("PUT mode auto") == 1 }
        XCTAssertEqual(log.count("PUT mode"), 2)
    }

    func testDismissingTheDialogDoesNotLoseTheConfirmedMode() async throws {
        let store = makeStore()
        await store.load()
        store.requestMode(.armed)
        // SwiftUI dismisses around the button action, before any task of its own can run.
        store.cancelPendingMode()
        let sent = store.confirmMode(.armed)
        XCTAssertEqual(store.changingMode, .armed, "Reserved synchronously")
        XCTAssertNil(store.confirmMode(.armed), "A second tap is refused")
        store.cancelPendingMode()
        await sent?.value
        XCTAssertEqual(log.count("PUT mode"), 1)
        XCTAssertEqual(store.status?.mode, .armed)

        let closing = store.confirmMode(.disarmed)
        store.clear()
        await closing?.value
        XCTAssertEqual(log.count("PUT mode"), 1, "Closed before sending")
    }

    func testAReloadStartedBeforeAnAckCannotUndoIt() async throws {
        await api.setStatus(.success(AlarmFixture.status(lastEvent: AlarmFixture.event("e1"))))
        let store = makeStore()
        await store.load()
        let event = try XCTUnwrap(store.events.first)
        await api.statusGate.arm()
        let stale = Task { await store.load() }
        try await waitUntil("reload in flight") { await self.api.statusGate.isWaiting }
        let acked = AlarmFixture.event("e1", acked: true)
        await api.setStatus(.success(AlarmFixture.status(lastEvent: acked)))
        await api.setPage(.init(events: [acked], nextCursor: nil), cursor: nil)
        await store.acknowledge(event)
        XCTAssertEqual(store.status?.lastEvent?.isAcknowledged, true)
        await api.statusGate.release()
        await stale.value
        XCTAssertEqual(store.status?.lastEvent?.isAcknowledged, true, "The read predates the ack")
        try await waitUntil("a fresh reload replaces the discarded one") { await self.api.statusLoads == 3 }
        try await waitUntil("idle") { !store.isLoading }
        XCTAssertEqual(store.events.map(\.isAcknowledged), [true])
    }

    func testOnlyAFiredEventCanBeAcknowledged() async throws {
        let store = makeStore()
        await store.load()
        for state in [AlarmEventState.pending, .cancelled, .unknown] {
            let event = AlarmFixture.event("e1", state: state)
            XCTAssertFalse(event.canAcknowledge)
            await store.acknowledge(event)
        }
        XCTAssertEqual(log.count("POST ack"), 0)
        XCTAssertTrue(AlarmFixture.event("e1").canAcknowledge)
        XCTAssertFalse(AlarmFixture.event("e1", acked: true).canAcknowledge)
    }

    private func ids(_ names: String...) -> [AlarmEventRecordWire] { names.map { AlarmFixture.event($0) } }

    /// Two loaded pages (e1...e4, next cursor c2); hestia then holds a newer e0.
    private func makeTwoPageStore() async -> AlarmStore {
        await api.setPage(.init(events: ids("e1", "e2"), nextCursor: "c1"), cursor: nil)
        await api.setPage(.init(events: ids("e3", "e4"), nextCursor: "c2"), cursor: "c1")
        let store = makeStore()
        await store.load()
        await store.loadMore()
        await api.setPage(.init(events: ids("e0", "e1"), nextCursor: "n1"), cursor: nil)
        await api.setPage(.init(events: ids("e2", "e3"), nextCursor: "n2"), cursor: "n1")
        await api.setPage(.init(events: ids("e4"), nextCursor: nil), cursor: "n2")
        return store
    }

    func testALiveRefreshKeepsTheLoadedPagesAndSwapsInOneStep() async throws {
        let store = await makeTwoPageStore()
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3", "e4"])
        await api.holdEvents(at: "n1")
        let refresh = Task { await store.refreshLive() }
        try await waitUntil("second page in flight") { await self.api.eventsGate.isWaiting }
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3", "e4"])
        XCTAssertEqual(store.nextCursor, "c2")
        await api.eventsGate.release()
        await refresh.value
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1", "e2", "e3"])
        XCTAssertEqual(store.nextCursor, "n2")

        await store.load()
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1"], "Pull to refresh starts over")
        XCTAssertEqual(store.nextCursor, "n1")
    }

    func testAFailedLaterPageKeepsTheOldList() async throws {
        let store = await makeTwoPageStore()
        await api.setPageError(.transient, cursor: "n1")
        await store.refreshLive()
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3", "e4"])
        XCTAssertEqual(store.nextCursor, "c2")
        XCTAssertEqual(store.failure, .load)
        XCTAssertFalse(store.isLoading)
    }

    func testLoadMoreDuringARefreshWaitsAndUsesItsCursor() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "n1")
        let refresh = Task { await store.refreshLive() }
        try await waitUntil("refresh in flight") { await self.api.eventsGate.isWaiting }
        let more = Task { await store.loadMore() }
        try await waitUntil("load more waiting") { store.isLoadingMore }
        await api.eventsGate.release()
        await refresh.value
        await more.value
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1", "e2", "e3", "e4"])
        XCTAssertFalse(store.hasMoreEvents)
        XCTAssertFalse(store.isLoadingMore)
        XCTAssertEqual(log.count("GET events c2"), 0)
    }

    func testLiveTriggersDuringAReloadRunOneRefreshAfterIt() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "n1")
        let refresh = Task { await store.refreshLive() }
        try await waitUntil("reload in flight") { await self.api.eventsGate.isWaiting }
        for _ in 0..<3 { await store.refreshLive() }
        XCTAssertEqual(log.count("GET status"), 2, "A flapping stream cannot discard the reload")
        await api.eventsGate.release()
        await refresh.value
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1", "e2", "e3"])
        try await waitUntil("one refresh after it") { self.log.count("GET status") == 3 && !store.isLoading }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(log.count("GET status"), 3)
    }

    func testAQueuedLoadMoreRunsBeforeTheQueuedRefresh() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "n1")
        let refresh = Task { await store.refreshLive() }
        try await waitUntil("reload in flight") { await self.api.eventsGate.isWaiting }
        let more = Task { await store.loadMore() }
        try await waitUntil("load more waiting") { store.isLoadingMore }
        await store.refreshLive()
        await api.eventsGate.release()
        await refresh.value
        await more.value
        try await waitUntil("refreshed last") { self.log.count("GET status") == 3 && !store.isLoading }
        let calls = log.all
        let page = try XCTUnwrap(calls.firstIndex(of: "GET events n2"))
        let last = try XCTUnwrap(calls.lastIndex(of: "GET status"))
        XCTAssertLessThan(page, last)
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1", "e2", "e3", "e4"])
    }

    func testALiveTriggerDoesNotInterruptLoadMore() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "c2")
        let more = Task { await store.loadMore() }
        try await waitUntil("load more in flight") { await self.api.eventsGate.isWaiting }
        await store.refreshLive()
        XCTAssertEqual(log.count("GET status"), 1)
        await api.eventsGate.release()
        await more.value
        try await waitUntil("refreshed after it") { self.log.count("GET status") == 2 && !store.isLoading }
        XCTAssertEqual(log.count("GET events c2"), 1)
    }

    func testAPullDuringLoadMoreRunsItAgain() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "c2")
        let more = Task { await store.loadMore() }
        try await waitUntil("load more in flight") { await self.api.eventsGate.isWaiting }
        await store.load()
        await api.eventsGate.release()
        await more.value
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1", "e2", "e3"])
        XCTAssertEqual(store.nextCursor, "n2")
    }

    func testClosingTheScreenEndsAWaitingLoadMore() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "n1")
        let refresh = Task { await store.refreshLive() }
        try await waitUntil("refresh in flight") { await self.api.eventsGate.isWaiting }
        let more = Task { await store.loadMore() }
        try await waitUntil("load more waiting") { store.isLoadingMore }
        store.clear()
        await more.value
        await api.eventsGate.release()
        await refresh.value
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3", "e4"])
    }

    func testALiveRefreshKeepsEveryLoadedPage() async throws {
        for page in 0..<7 {
            await api.setPage(.init(events: ids("a\(page)", "b\(page)"), nextCursor: "p\(page + 1)"),
                              cursor: page == 0 ? nil : "p\(page)")
        }
        let store = makeStore()
        await store.load()
        for _ in 0..<5 { await store.loadMore() }
        XCTAssertEqual(store.events.count, 12)
        await store.refreshLive()
        XCTAssertEqual(store.events.count, 12)
        XCTAssertEqual(store.nextCursor, "p6")
    }

    func testARefreshThatOnlyGetsRepeatedRowsEnds() async throws {
        let store = await makeTwoPageStore()
        await api.setPage(.init(events: ids("e0", "e1"), nextCursor: "n1"), cursor: "n1")
        let before = log.count("GET events n1")
        await store.refreshLive()
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1"])
        XCTAssertEqual(log.count("GET events n1") - before, 1)
        await store.loadMore()
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1"])
        XCTAssertFalse(store.hasMoreEvents, "Load more cannot repeat the same page")
        await store.refreshLive()
        XCTAssertFalse(store.hasMoreEvents, "A live refresh does not bring it back")
        await api.setStatus(.failure(.forbidden))
        await store.refreshLive()
        XCTAssertEqual(store.events, [])
        await api.setStatus(.success(AlarmFixture.status()))
        store.accessConfirmed()
        try await waitUntil("read again") { store.status != nil }
        XCTAssertFalse(store.hasMoreEvents, "Nor does the read after a refusal")
        await store.load()
        XCTAssertTrue(store.hasMoreEvents, "A pull starts over")
    }

    func testAnAckDuringAPullKeepsThePageLoadedAfterIt() async throws {
        let store = await makeTwoPageStore()
        await api.setPage(.init(events: ids("e5"), nextCursor: nil), cursor: "c2")
        await api.setPage(.init(events: ids("e1", "e2"), nextCursor: "c1"), cursor: nil)
        await api.statusGate.arm()
        let pull = Task { await store.load() }
        try await waitUntil("pull in flight") { await self.api.statusGate.isWaiting }
        let more = Task { await store.loadMore() }
        try await waitUntil("load more waiting") { store.isLoadingMore }
        await store.acknowledge(try XCTUnwrap(store.events.first))
        await more.value
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3", "e4", "e5"])
        try await waitUntil("refreshed after it") { self.log.count("GET status") == 3 && !store.isLoading }
        await api.statusGate.release()
        await pull.value
        XCTAssertEqual(store.events.map(\.id), ["e1", "e2", "e3", "e4", "e5"])
    }

    /// Lets the main-actor tasks created so far start, then waits for the reads they began.
    private func settle(_ store: AlarmStore) async throws {
        for _ in 0..<3 {
            await Task { @MainActor in }.value
            try await waitUntil("idle") { !store.isLoading }
        }
    }

    func testABurstOfLiveCallbacksReloadsOnce() async throws {
        let store = await makeTwoPageStore()
        await api.holdEvents(at: "n1")
        for _ in 0..<4 { store.liveEventReceived() }
        try await waitUntil("reload in flight") { await self.api.eventsGate.isWaiting }
        await Task { @MainActor in }.value
        await api.eventsGate.release()
        try await settle(store)
        XCTAssertEqual(log.count("GET status"), 2, "One read covers callbacks from before it began")

        // Those that arrive during the read get one more.
        await api.holdEvents(at: "n1")
        store.liveEventReceived()
        try await waitUntil("reload in flight") { await self.api.eventsGate.isWaiting }
        for _ in 0..<4 { store.liveEventReceived() }
        await Task { @MainActor in }.value
        await api.eventsGate.release()
        try await settle(store)
        XCTAssertEqual(log.count("GET status"), 4)
    }

    func testAWriteDuringAPullReloadsFromPageOne() async throws {
        let store = await makeTwoPageStore()
        await api.statusGate.arm()
        let pull = Task { await store.load() }
        try await waitUntil("pull in flight") { await self.api.statusGate.isWaiting }
        await store.setMode(.armed)
        try await waitUntil("reloaded") { self.log.count("GET status") == 3 && !store.isLoading }
        await api.statusGate.release()
        await pull.value
        XCTAssertEqual(store.events.map(\.id), ["e0", "e1"])
    }

    func testPollingRefreshesOnlyWhileNoStreamIsConnected() async throws {
        let polling = Locked(true)
        let checks = Locked(0)
        let clock = PollClock()
        let store = AlarmStore(api: api, target: AlarmFixture.target, canControl: { true },
                               needsPolling: { polling.withLock { $0 } },
                               verifyAccess: { checks.withLock { $0 += 1 } },
                               sleep: clock.sleep)
        let visible = Task { await store.refreshWhileVisible() }
        try await waitUntil("sleeping") { clock.sleeps.count == 1 }
        XCTAssertEqual(clock.sleeps, [.seconds(30)])
        XCTAssertEqual(log.count("GET status"), 0)
        XCTAssertEqual(checks.withLock { $0 }, 0)
        clock.tick()
        try await waitUntil("polled") { clock.sleeps.count == 2 }
        XCTAssertEqual(log.count("GET status"), 1)
        XCTAssertEqual(checks.withLock { $0 }, 0)
        polling.withLock { $0 = false }
        clock.tick()
        try await waitUntil("quiet access check") { clock.sleeps.count == 3 }
        XCTAssertEqual(log.count("GET status"), 1)
        XCTAssertEqual(checks.withLock { $0 }, 1)
        visible.cancel()
        await visible.value
        XCTAssertEqual(log.count("GET status"), 1, "Closing the screen ends polling")
        XCTAssertEqual(checks.withLock { $0 }, 1)
    }

    func testSetHomeHereReportsSaveFailedInsteadOfLocationFailedWhenStorageThrows() async throws {
        let store = WritablePresenceStore()
        store.isEnabled = true
        store.failHomeSave = true
        let location = CountingPresenceLocation()
        let reporter = PresenceReporter(api: nil, location: location, store: store)
        reporter.isAllowed = { true }

        // A location failure still reports locationFailed.
        let failedOnLocation = await reporter.setHomeHere()
        XCTAssertFalse(failedOnLocation)
        XCTAssertEqual(reporter.notice, .locationFailed)

        // A storage failure after finding the location reports saveFailed instead.
        location.fix = .success(HomeLocation(latitude: 10.5, longitude: 20.25))
        let saved = await reporter.setHomeHere()
        XCTAssertFalse(saved)
        XCTAssertFalse(reporter.hasHome)
        XCTAssertEqual(reporter.notice, .saveFailed)
        XCTAssertEqual(reporter.notice?.message.key, "Couldn’t save the change. Try again.")
    }

    func testInitialLoadFailureOffersRetryOnlyWhenRetryCanHelp() async {
        let store = AlarmStore(api: api, target: AlarmFixture.target, canControl: { true })
        XCTAssertFalse(store.canRetryInitialLoad)

        await api.setStatus(.failure(.transient))
        await store.load()
        XCTAssertNil(store.status)
        XCTAssertEqual(store.failure, .load)
        XCTAssertTrue(store.canRetryInitialLoad)

        await api.setStatus(.failure(.unavailable))
        await store.load()
        XCTAssertEqual(store.failure, .unavailable)
        XCTAssertFalse(store.canRetryInitialLoad)

        await api.setStatus(.success(AlarmFixture.status()))
        await store.load()
        XCTAssertNotNil(store.status)
        XCTAssertFalse(store.canRetryInitialLoad)

        let refusedStore = AlarmStore(api: api, target: AlarmFixture.target, canControl: { true })
        await api.setStatus(.failure(.forbidden))
        await refusedStore.load()
        XCTAssertEqual(refusedStore.failure, .forbidden)
        XCTAssertFalse(refusedStore.canRetryInitialLoad)
    }

    func testPollingExitsWhenTheStoreIsNoLongerCurrent() async throws {
        let clock = PollClock()
        let store = AlarmStore(api: api, target: AlarmFixture.target, canControl: { true },
                               isCurrent: { [unowned self] in current }, needsPolling: { true }, sleep: clock.sleep)
        let finished = Locked(false)
        let visible = Task {
            await store.refreshWhileVisible()
            finished.withLock { $0 = true }
        }
        defer { visible.cancel() }
        try await waitUntil("the first poll sleep") { clock.sleeps.count == 1 }
        clock.tick()
        try await waitUntil("the second poll sleep") { clock.sleeps.count == 2 }
        XCTAssertEqual(log.count("GET status"), 1)

        current = false
        clock.tick()
        try await waitUntil("the stale store's polling loop exiting") { finished.withLock { $0 } }

        XCTAssertFalse(store.isCleared)
        XCTAssertEqual(log.count("GET status"), 1)
        XCTAssertEqual(clock.sleeps, [.seconds(30), .seconds(30)])
    }

    func testModeDoubleTapSendsOnce() async throws {
        let store = makeStore()
        await store.load()
        await api.modeGate.arm()
        let first = Task { await store.setMode(.armed) }
        try await waitUntil("in flight") { await self.api.modeGate.isWaiting }
        XCTAssertEqual(store.changingMode, .armed)
        await store.setMode(.armed)
        await store.setMode(.disarmed)
        store.requestMode(.disarmed)
        XCTAssertNil(store.pendingConfirmation)
        await api.modeGate.release()
        await first.value
        XCTAssertEqual(log.count("PUT mode"), 1)
        XCTAssertNil(store.changingMode)
        XCTAssertEqual(store.status?.mode, .armed)
        XCTAssertEqual(store.status?.effectiveArmed, true)
    }

    func testModeFailureShowsANotice() async throws {
        let store = makeStore()
        await store.load()
        await api.setModeError(.rejected)
        await store.setMode(.armed)
        XCTAssertEqual(store.failure, .mode)
        XCTAssertEqual(store.status?.mode, .auto)
    }

    // MARK: Members that Auto doesn't count

    private func choices(_ store: AlarmStore) -> [Bool?] {
        AlarmFixture.uncounted.map { store.leaveOutChoice(for: $0)?.leftOut }
    }

    func testOnlyMembersWhoHoldAutoBackOrWereLeftOutHaveAButton() async throws {
        let store = await makeManagerStore()
        XCTAssertEqual(choices(store), [true, true, false, nil, nil])
        XCTAssertEqual(store.leaveOutChoice(for: AlarmFixture.uncounted[0]), .init(username: "gone", leftOut: true))

        await api.setStatus(.success(AlarmFixture.status(members: [], uncounted: AlarmFixture.uncounted)))
        await store.load()
        XCTAssertEqual(choices(store), [nil, nil, false, nil, nil],
                       "With nobody counted, leaving somebody out changes nothing")
    }

    func testAMemberIsLeftOutOnlyAfterTheQuestionAndWithBothGrants() async throws {
        let store = await makeManagerStore()
        let choice = AlarmLeaveOut(username: "gone", leftOut: true)
        manages = false
        XCTAssertEqual(choices(store), [nil, nil, nil, nil, nil], "Needs system.manage_users")
        store.requestLeaveOut(choice)
        XCTAssertNil(store.pendingLeaveOut)
        XCTAssertNil(store.confirmLeaveOut(choice))

        manages = true
        store.requestLeaveOut(choice)
        XCTAssertEqual(store.pendingLeaveOut, choice)
        XCTAssertTrue(store.isConfirmingLeaveOut)
        control = false
        XCTAssertFalse(store.isConfirmingLeaveOut, "The question goes away with the grant")
        XCTAssertNil(store.confirmLeaveOut(choice), "Needs alarm.control")

        control = true
        store.requestLeaveOut(choice)
        store.cancelLeaveOut()
        XCTAssertFalse(store.isConfirmingLeaveOut)
        XCTAssertEqual(log.count("POST leave-out"), 0)

        await store.confirmLeaveOut(choice)?.value
        await store.confirmLeaveOut(.init(username: "excused", leftOut: false))?.value
        XCTAssertEqual(log.all.filter { $0.hasPrefix("POST") }, ["POST leave-out gone true", "POST leave-out excused false"])
    }

    func testAChoiceIsSentOnceAndTheStatusAfterItIsShown() async throws {
        let store = await makeManagerStore()
        let choice = AlarmLeaveOut(username: "gone", leftOut: true)
        store.requestLeaveOut(choice)
        await api.leaveOutGate.arm()
        // SwiftUI dismisses around the button action, before any task of its own can run.
        store.cancelLeaveOut()
        let sent = store.confirmLeaveOut(choice)
        XCTAssertEqual(store.changingMember, "gone", "Reserved synchronously")
        XCTAssertNil(store.confirmLeaveOut(choice), "A second tap is refused")
        XCTAssertNil(store.confirmLeaveOut(.init(username: "kept", leftOut: true)), "And so is another member")
        store.requestLeaveOut(choice)
        XCTAssertNil(store.pendingLeaveOut)

        try await waitUntil("in flight") { await self.api.leaveOutGate.isWaiting }
        await api.statusGate.arm()
        let armed = AlarmStatusWire(mode: .auto, modeSetBy: nil, modeSetAt: 1, effectiveArmed: true, household: .empty,
                                    members: [.init(username: "owner", presence: .away)], lastEvent: nil,
                                    uncountedMembers: [.init(username: "gone", status: .leftOut)])
        await api.setStatus(.success(armed))
        await api.leaveOutGate.release()
        try await waitUntil("read again") { await self.api.statusGate.isWaiting }
        XCTAssertEqual(store.changingMember, "gone", "The buttons wait for the new list")
        await api.statusGate.release()
        await sent?.value
        XCTAssertNil(store.changingMember)
        XCTAssertEqual(store.status, armed, "Leaving somebody out can arm the alarm at once")
        XCTAssertEqual(log.count("POST leave-out"), 1)
        XCTAssertNil(store.failure)
    }

    func testASavedChoiceSaysWhetherTheAlarmIsArmedEvenIfTheNextReadFails() async throws {
        let store = await makeManagerStore()
        await api.setStatus(.success(AlarmFixture.status(idle: .memberNotCounted, uncounted: AlarmFixture.uncounted)))
        await store.load()
        XCTAssertEqual(store.status?.idleReason, .memberNotCounted)
        await api.setStatus(.failure(.transient))

        await store.confirmLeaveOut(.init(username: "gone", leftOut: true))?.value
        XCTAssertEqual(store.status?.effectiveArmed, true)
        XCTAssertNil(store.status?.idleReason, "Why Auto couldn't arm doesn't hold any more")
        XCTAssertEqual(store.failure, .load)

        await store.confirmLeaveOut(.init(username: "excused", leftOut: false))?.value
        XCTAssertEqual(store.status?.effectiveArmed, false)
        XCTAssertEqual(store.failure, .load)
    }

    func testTheAnswerToAChoiceDoesNotReplaceTheOneToALaterModeChange() async throws {
        let store = await makeManagerStore()
        await api.leaveOutGate.arm()
        let sent = store.confirmLeaveOut(.init(username: "gone", leftOut: true))
        try await waitUntil("in flight") { await self.api.leaveOutGate.isWaiting }
        await api.setStatus(.failure(.transient))
        await store.setMode(.disarmed)
        await api.leaveOutGate.release()
        await sent?.value
        XCTAssertEqual(store.status?.mode, .disarmed)
        XCTAssertEqual(store.status?.effectiveArmed, false)
    }

    func testTheAnswerToAChoiceDoesNotReplaceTheOneToAutoSetAgainMeanwhile() async throws {
        let store = await makeManagerStore()
        await api.leaveOutGate.arm()
        let sent = store.confirmLeaveOut(.init(username: "excused", leftOut: false))
        try await waitUntil("in flight") { await self.api.leaveOutGate.isWaiting }
        await api.setStatus(.failure(.transient))
        await api.setAutoArms(true)
        await store.setMode(.disarmed)
        await store.setMode(.auto)
        await api.leaveOutGate.release()
        await sent?.value
        XCTAssertEqual(store.status?.mode, .auto)
        XCTAssertEqual(store.status?.effectiveArmed, true, "Armed by the later change")
    }

    func testAReadStartedBeforeAChoiceCannotShowTheOldList() async throws {
        let store = await makeManagerStore()
        await api.statusGate.arm()
        let early = Task { await store.load() }
        try await waitUntil("held read") { await self.api.statusGate.isWaiting }
        let after = AlarmFixture.status(uncounted: [.init(username: "gone", status: .leftOut)])
        await api.setStatus(.success(after))
        await store.confirmLeaveOut(.init(username: "gone", leftOut: true))?.value
        XCTAssertEqual(store.status, after)
        await api.statusGate.release()
        await early.value
        XCTAssertEqual(store.status, after)
    }

    func testTheQuestionGoesAwayOnceThereIsNothingToAsk() async throws {
        let choice = AlarmLeaveOut(username: "gone", leftOut: true)
        let counted = await makeManagerStore()
        counted.requestLeaveOut(choice)
        await counted.refreshLive()
        XCTAssertEqual(counted.pendingLeaveOut, choice, "The same list changes nothing")
        await api.setStatus(.success(AlarmFixture.status(uncounted: [.init(username: "kept", status: .held)])))
        await counted.refreshLive()
        XCTAssertNil(counted.pendingLeaveOut, "Counted again")

        let changed = await makeManagerStore()
        changed.requestLeaveOut(choice)
        await changed.setMode(.disarmed)
        XCTAssertNil(changed.pendingLeaveOut, "Not in Auto any more")
    }

    func testAStaleChoiceReadsTheListWithoutANotice() async throws {
        for error in [AlarmAPIError.conflict, .notFound] {
            let store = await makeManagerStore()
            let loads = await api.statusLoads
            await api.setLeaveOutError(error)
            await store.confirmLeaveOut(.init(username: "gone", leftOut: true))?.value
            let after = await api.statusLoads
            XCTAssertEqual(after, loads + 1, "\(error)")
            XCTAssertNil(store.failure, "\(error)")
            XCTAssertNil(store.changingMember, "\(error)")
        }
    }

    func testAFailedChoiceSaysSoAndIsReadAgainOnlyIfItMayHaveBeenSaved() async throws {
        let cases: [(AlarmAPIError, AlarmStore.Failure?, Int)] = [
            (.transient, .member, 1), (.unavailable, .member, 1),
            (.rejected, .member, 0), (.rateLimited(retryAfter: 3), .rateLimited, 0),
            (.forbidden, .memberRefused, 0), (.unauthorized, nil, 0),
        ]
        for (error, failure, reads) in cases {
            let store = await makeManagerStore()
            let loads = await api.statusLoads
            await api.setLeaveOutError(error)
            await store.confirmLeaveOut(.init(username: "gone", leftOut: true))?.value
            let after = await api.statusLoads
            XCTAssertEqual(after - loads, reads, "\(error)")
            XCTAssertEqual(store.failure, failure, "\(error)")
            XCTAssertNil(store.changingMember, "\(error)")
            XCTAssertNotNil(store.status, "\(error): the screen stays")
        }
        XCTAssertEqual(forbidden, 1)
        XCTAssertEqual(unauthorized, 1)
        XCTAssertEqual(AlarmStore.Failure.member.message.key, "Couldn’t save the change. Try again.")
        XCTAssertEqual(AlarmStore.Failure.memberRefused.message.key, "The server refused the change.")
    }

    func testALostAnswerLeavesANoticeOnlyWhileTheListStillOffersTheChoice() async throws {
        let gone = AlarmLeaveOut(username: "gone", leftOut: true)
        let back = AlarmLeaveOut(username: "excused", leftOut: false)
        let cases: [(AlarmLeaveOut, AlarmMode, [AlarmUncountedMemberWire], AlarmStore.Failure?)] = [
            (gone, .auto, [.init(username: "gone", status: .leftOut)], nil),
            (gone, .auto, [], nil),
            (gone, .armed, [.init(username: "gone", status: .missing)], nil),
            (gone, .auto, [.init(username: "gone", status: .held), .init(username: "kept", status: .leftOut)], .member),
            (back, .auto, [.init(username: "excused", status: .missing)], nil),
            (back, .auto, [.init(username: "excused", status: .leftOut)], .member),
        ]
        for (choice, mode, list, notice) in cases {
            let store = await makeManagerStore()
            await api.setLeaveOutError(.transient)
            await api.setStatus(.success(AlarmFixture.status(mode: mode, uncounted: list)))
            await store.confirmLeaveOut(choice)?.value
            XCTAssertEqual(store.status?.uncountedMembers, list)
            XCTAssertEqual(store.failure, notice, "\(choice), then \(mode) \(list)")
        }
    }

    func testANewChoiceClearsOnlyTheNoticeOfAnEarlierOne() async throws {
        let store = await makeManagerStore()
        let choice = AlarmLeaveOut(username: "gone", leftOut: true)
        for (error, notice) in [(AlarmAPIError.forbidden, AlarmStore.Failure.memberRefused), (.transient, .member)] {
            await api.setLeaveOutError(error)
            await store.confirmLeaveOut(choice)?.value
            XCTAssertEqual(store.failure, notice)
            await api.setLeaveOutError(.conflict)
            let again = store.confirmLeaveOut(choice)
            XCTAssertNil(store.failure, "Gone before the answer")
            await again?.value
            XCTAssertNil(store.failure)
        }
        await api.setLeaveOutError(nil)

        await api.setModeError(.forbidden)
        await store.setMode(.armed)
        await api.setStatus(.success(AlarmFixture.status()))
        await store.confirmLeaveOut(choice)?.value
        XCTAssertEqual(store.status?.uncountedInAuto, [], "Nothing is offered any more")
        XCTAssertEqual(store.failure, .modeRefused)
    }

    func testClosingTheScreenOrLosingAccessEndsAChoice() async throws {
        let choice = AlarmLeaveOut(username: "gone", leftOut: true)
        let asked = await makeManagerStore()
        asked.requestLeaveOut(choice)
        asked.clear()
        XCTAssertNil(asked.pendingLeaveOut)

        let closed = await makeManagerStore()
        let unsent = closed.confirmLeaveOut(choice)
        closed.clear()
        await unsent?.value
        XCTAssertNil(closed.changingMember)
        XCTAssertEqual(log.count("POST leave-out"), 0, "Closed before sending")
        XCTAssertEqual(choices(closed), [nil, nil, nil, nil, nil])

        let late = await makeManagerStore()
        await api.leaveOutGate.arm()
        let pending = late.confirmLeaveOut(choice)
        try await waitUntil("in flight") { await self.api.leaveOutGate.isWaiting }
        let loads = await api.statusLoads
        late.clear()
        await api.leaveOutGate.release()
        await pending?.value
        let after = await api.statusLoads
        XCTAssertEqual(after, loads, "An answer after closing reads nothing")

        let refused = await makeManagerStore()
        refused.requestLeaveOut(choice)
        await api.setStatus(.failure(.forbidden))
        await refused.load()
        XCTAssertNil(refused.pendingLeaveOut, "The refused read took the list away")
    }

    func testAChangedModeKeepsTheUncountedMembersAndDropsTheOldReason() async throws {
        let store = await makeManagerStore()
        await api.setStatus(.success(AlarmFixture.status(idle: .memberNotCounted, uncounted: AlarmFixture.uncounted)))
        await store.load()
        XCTAssertEqual(store.status?.idleReason, .memberNotCounted)
        await api.statusGate.arm()
        let change = Task { await store.setMode(.disarmed) }
        try await waitUntil("mode applied") { store.status?.mode == .disarmed }
        XCTAssertNil(store.status?.autoIdleReason)
        XCTAssertEqual(store.status?.uncountedMembers, AlarmFixture.uncounted)
        XCTAssertEqual(store.status?.uncountedInAuto, [], "They matter only in Auto")
        await api.statusGate.release()
        await change.value
    }

    func testAnAcknowledgementKeepsTheReasonAndTheUncountedMembers() async throws {
        let store = await makeManagerStore()
        await api.setStatus(.success(AlarmFixture.status(lastEvent: AlarmFixture.event("e1"), idle: .silentDevices,
                                                         uncounted: AlarmFixture.uncounted)))
        await store.load()
        await store.acknowledge(AlarmFixture.event("e1"))
        XCTAssertEqual(store.status?.lastEvent?.isAcknowledged, true)
        XCTAssertEqual(store.status?.idleReason, .silentDevices)
        XCTAssertEqual(store.status?.uncountedInAuto, AlarmFixture.uncounted)
    }

    func testAcknowledgeDoubleTapSendsOnceAndUpdatesTheEvent() async throws {
        await api.setStatus(.success(AlarmFixture.status(lastEvent: AlarmFixture.event("e1"))))
        let store = makeStore()
        await store.load()
        let event = try XCTUnwrap(store.events.first)
        await api.ackGate.arm()
        let first = Task { await store.acknowledge(event) }
        try await waitUntil("in flight") { await self.api.ackGate.isWaiting }
        XCTAssertTrue(store.acknowledging.contains("e1"))
        await store.acknowledge(event)
        await api.ackGate.release()
        await first.value
        XCTAssertEqual(log.count("POST ack"), 1)
        XCTAssertTrue(store.events[0].isAcknowledged)
        XCTAssertEqual(store.status?.lastEvent?.isAcknowledged, true)
        XCTAssertTrue(store.acknowledging.isEmpty)
        await store.acknowledge(store.events[0])
        XCTAssertEqual(log.count("POST ack"), 1, "An acknowledged event is not sent again")
    }

    func testAcknowledgeConflictReloadsAndOtherFailuresShowANotice() async throws {
        let store = makeStore()
        await store.load()
        let event = try XCTUnwrap(store.events.first)
        await api.setAckError(.conflict)
        await store.acknowledge(event)
        try await waitUntil("reloaded") { await self.api.statusLoads >= 2 }
        await api.setAckError(.notFound)
        await store.acknowledge(event)
        try await waitUntil("reloaded again") { await self.api.statusLoads >= 3 }
        await api.setAckError(.transient)
        await store.acknowledge(event)
        XCTAssertEqual(store.failure, .acknowledge)
    }

    func testReadOnlyWithoutControlSendsNothing() async throws {
        control = false
        let store = makeStore()
        await store.load()
        XCTAssertFalse(store.canControl)
        store.requestMode(.armed)
        await store.setMode(.armed)
        await store.acknowledge(AlarmFixture.event("e1"))
        XCTAssertNil(store.pendingConfirmation)
        XCTAssertEqual(log.count("PUT"), 0)
        XCTAssertEqual(log.count("POST"), 0)
    }

    func testClearAndAStaleSessionDiscardLateResults() async throws {
        let store = makeStore()
        await store.load()
        await api.modeGate.arm()
        let pending = Task { await store.setMode(.armed) }
        try await waitUntil("in flight") { await self.api.modeGate.isWaiting }
        store.clear()
        XCTAssertTrue(store.isCleared)
        XCTAssertFalse(store.canControl)
        await api.modeGate.release()
        await pending.value
        XCTAssertEqual(store.status?.mode, .auto, "A response after clear changes nothing")
        await store.load()
        store.liveEventReceived()
        let loads = await api.statusLoads
        XCTAssertEqual(loads, 1)

        current = false
        let stale = makeStore()
        await stale.load()
        XCTAssertNil(stale.status)
    }
}

// MARK: - Wire and client

final class AlarmWireTests: XCTestCase {
    func testStatusAndEventsDecodeAndUnknownEnumsDegrade() throws {
        let status = try JSONDecoder().decode(AlarmStatusWire.self, from: Data(AlarmFixture.statusJSON.utf8))
        XCTAssertEqual(status.mode, .auto)
        XCTAssertEqual(status.household, .occupied)
        XCTAssertEqual(status.members, [.init(username: "owner", presence: .home)])
        XCTAssertNil(status.lastEvent)
        XCTAssertNil(try JSONDecoder().decode(AlarmStatusWire.self, from: Data("""
        {"mode":"auto","mode_set_by":null,"mode_set_at":1,"effective_armed":false,"household":"empty",
         "members":[],"last_event":null}
        """.utf8)).modeSetBy)

        let future = """
        {"mode":"vacation","mode_set_by":null,"mode_set_at":1,"effective_armed":true,"household":"partial",
         "members":[{"username":"guest","presence":"elsewhere"}],
         "last_event":{"id":"e9","node":3,"kind":"glass","occurred_at":2,"state":"silenced","acked_by":null,"acked_at":null}}
        """
        let degraded = try JSONDecoder().decode(AlarmStatusWire.self, from: Data(future.utf8))
        XCTAssertEqual(degraded.mode, .unknown)
        XCTAssertEqual(degraded.household, .unknown)
        XCTAssertEqual(degraded.members.first?.presence, .unknown)
        XCTAssertEqual(degraded.lastEvent?.kind, .unknown)
        XCTAssertEqual(degraded.lastEvent?.state, .unknown)

        let page = try JSONDecoder().decode(AlarmEventsPageWire.self, from: Data("""
        {"events":[{"id":"e1","node":7,"kind":"motion","occurred_at":1765000100.25,"state":"pending",
                    "acked_by":"owner","acked_at":1765000200}],"next_cursor":null}
        """.utf8))
        XCTAssertEqual(page.events.first?.kind, .motion)
        XCTAssertEqual(page.events.first?.isAcknowledged, true)
        XCTAssertEqual(page.events.first?.occurredDate, Date(timeIntervalSince1970: 1_765_000_100.25))
        XCTAssertNil(page.nextCursor)
    }

    func testUncountedMembersAndTheIdleReasonDecodeAndMatterOnlyInAuto() throws {
        func status(_ fields: String, mode: String = "auto") throws -> AlarmStatusWire {
            try JSONDecoder().decode(AlarmStatusWire.self, from: Data("""
            {"mode":"\(mode)","mode_set_by":null,"mode_set_at":1,"effective_armed":false,"household":"unknown",
             "members":[{"username":"owner","presence":"home"}],"last_event":null\(fields)}
            """.utf8))
        }
        let listed = #","auto_idle_reason":"member_not_counted","uncounted_members":[{"username":"gone","status":"missing"},"#
            + #"{"username":"kept","status":"held"},{"username":"excused","status":"left_out"},"#
            + #"{"username":"phoneless","status":"never_counted"},{"username":"future","status":"on_holiday"}]"#
        let current = try status(listed)
        XCTAssertEqual(current.idleReason, .memberNotCounted)
        XCTAssertEqual(current.uncountedInAuto, AlarmFixture.uncounted, "An unknown status still means not counted")
        XCTAssertFalse(current.isNobodyCounted)
        XCTAssertTrue(current.canStartAfresh)

        for mode in ["armed", "disarmed", "vacation"] {
            let other = try status(listed, mode: mode)
            XCTAssertNil(other.idleReason, mode)
            XCTAssertEqual(other.uncountedInAuto, [], mode)
            XCTAssertFalse(other.canStartAfresh, mode)
        }
        for (value, reason) in [("no_device", AlarmIdleReason.noDevice), ("silent_devices", .silentDevices),
                                ("location_unknown", .locationUnknown), ("something_new", .unknown)] {
            XCTAssertEqual(try status(#","auto_idle_reason":"\#(value)""#).idleReason, reason)
        }
        let armable = try status(#","auto_idle_reason":null,"uncounted_members":[]"#)
        XCTAssertNil(armable.idleReason)
        XCTAssertEqual(armable.uncountedInAuto, [])
        let older = try status("")
        XCTAssertNil(older.idleReason)
        XCTAssertNil(older.uncountedMembers)
        XCTAssertEqual(older.uncountedInAuto, [])
        XCTAssertFalse(older.canStartAfresh)
        let missing = try status(#","uncounted_members":[{"username":"gone","status":"missing"}]"#)
        XCTAssertFalse(missing.canStartAfresh, "Only a hold ends with the mode")
        XCTAssertFalse(AlarmFixture.status(members: [], uncounted: AlarmFixture.uncounted).canStartAfresh,
                       "With nobody counted there is nothing to wait for")
    }

    func testEveryReasonAndUncountedStatusHasItsOwnText() {
        let reasons = [AlarmIdleReason.noDevice, .silentDevices, .locationUnknown, .memberNotCounted, .unknown]
        XCTAssertEqual(Set(reasons.map { AlarmPresentation.idle($0).key }).count, reasons.count)
        let states = [AlarmUncountedStatus.missing, .held, .leftOut, .neverCounted, .unknown]
        XCTAssertEqual(Set(states.map { AlarmPresentation.uncounted($0, nobodyCounted: false).key }).count, states.count)
        XCTAssertEqual(Set(states.map { AlarmPresentation.uncounted($0, nobodyCounted: true).key }),
                       ["Automatic mode doesn’t check whether they’re home."], "The reasons don't matter then")

        let out = AlarmLeaveOut(username: "gone", leftOut: true), back = AlarmLeaveOut(username: "gone", leftOut: false)
        XCTAssertEqual(AlarmPresentation.leaveOutTitle(out).key, "Leave %@ out?")
        XCTAssertEqual(AlarmPresentation.leaveOutTitle(back).key, "Stop leaving %@ out?")
        XCTAssertTrue(AlarmPresentation.leaveOutMessage(out).key.hasPrefix("Automatic mode will arm the alarm"))
        XCTAssertTrue(AlarmPresentation.leaveOutMessage(back).key.hasPrefix("If the alarm is armed, this can turn it off"))
    }

    func testPresentationCoversEveryValue() {
        for mode in [AlarmMode.auto, .armed, .disarmed, .unknown] { XCTAssertFalse(AlarmPresentation.mode(mode).key.isEmpty) }
        for value in [AlarmHousehold.empty, .occupied, .unknown] { XCTAssertFalse(AlarmPresentation.household(value).key.isEmpty) }
        for value in [PresenceState.home, .away, .unknown] { XCTAssertFalse(AlarmPresentation.presence(value).key.isEmpty) }
        for value in [AlarmEventKind.door, .motion, .unknown] { XCTAssertFalse(AlarmPresentation.kind(value).key.isEmpty) }
        for value in [AlarmEventState.pending, .fired, .cancelled, .unknown] {
            XCTAssertFalse(AlarmPresentation.state(value).key.isEmpty)
        }
        XCTAssertEqual(AlarmSettableMode.armed.mode, .armed)
    }

    func testAlarmSSEFrameIsItsOwnEvent() {
        XCTAssertEqual(EventStream.event(for: #"{"type":"alarm","id":"e1","kind":"door","node":7,"ts":1,"state":"fired"}"#),
                       .alarm)
        XCTAssertEqual(EventStream.event(for: #"{"type":"state","node":7}"#), .change(node: 7))
        XCTAssertEqual(EventStream.event(for: "not json"), .change(node: nil))
        let snapshot = SSESessionSnapshot(origin: AlarmFixture.origin, contractVersion: AlarmContract.liveEventVersion)
        XCTAssertEqual(snapshot.contractVersion, "0.90.0")
        XCTAssertNil(SSESessionSnapshot(origin: AlarmFixture.origin).contractVersion)
    }
}

private final class AlarmTransport: ClientTransport, @unchecked Sendable {
    struct Record: Sendable {
        let method: HTTPRequest.Method
        let path: String?
        let authorization: String?
        let cookie: String?
        let contract: String?
        let body: [String: String]
    }

    private let lock = NSLock()
    private var recorded: [Record] = []
    var status = 200
    var json = #"{"ok":true}"#
    var retryAfter: String?
    var contentType: String? = "application/json"
    var featuresJSON: String?
    var memberProbeResponse: (status: Int, json: String)?
    var routeResponse: (@Sendable (Record) -> (status: Int, json: String)?)?
    var onBody: (@Sendable (Data) -> Void)?

    var records: [Record] { lock.withLock { recorded } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var decoded: [String: String] = [:]
        if let body {
            let data = try await Data(collecting: body, upTo: 4096)
            onBody?(data)
            decoded = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        let record = Record(method: request.method, path: request.path, authorization: request.headerFields[.authorization],
                            cookie: request.headerFields[.cookie],
                            contract: request.headerFields[AlarmFixture.contractHeader], body: decoded)
        lock.withLock { recorded.append(record) }
        if let override = routeResponse?(record) {
            var response = HTTPResponse(status: .init(code: override.status))
            response.headerFields[.contentType] = "application/json"
            return (response, HTTPBody(override.json))
        }
        if request.path == "/api/auth/features" {
            let memberProbe = request.headerFields[AlarmFixture.contractHeader] == AlarmContract.memberAccessProbeVersion
            let override = memberProbe ? memberProbeResponse : nil
            if let features = override?.json ?? featuresJSON {
                var response = HTTPResponse(status: .init(code: override?.status ?? 200))
                response.headerFields[.contentType] = "application/json"
                return (response, HTTPBody(features))
            }
        }
        var response = HTTPResponse(status: .init(code: status))
        response.headerFields[.contentType] = contentType
        if json.isEmpty { response.headerFields[.contentLength] = "0" }
        if let retryAfter { response.headerFields[HTTPField.Name("Retry-After")!] = retryAfter }
        return (response, HTTPBody(json))
    }
}

final class AlarmClientTests: XCTestCase {
    func testAlarm0103ProbeRequiresAllVersionedBooleansAndSendsNoBearer() async throws {
        let cases: [(Int, String, Bool?)] = [
            (200, AlarmFixture.modernFeaturesJSON, true),
            (200, AlarmFixture.legacyFeaturesJSON, false),
            (200, AlarmFixture.modernFeaturesJSON.replacingOccurrences(of: #""budget_native_edit":false"#,
                                                                      with: #""budget_native_edit":"false""#), nil),
            (200, AlarmFixture.modernFeaturesJSON.replacingOccurrences(of: #","budget_delegated_read":false"#,
                                                                      with: ""), nil),
            (200, "<html>Unavailable</html>", nil),
            (503, AlarmFixture.modernFeaturesJSON, nil),
        ]
        for (status, body, supported) in cases {
            let transport = AlarmTransport()
            transport.featuresJSON = AlarmFixture.modernFeaturesJSON
            transport.memberProbeResponse = (status, body)
            let features = try await APIClient(transport: transport).probeFeatures(on: AlarmFixture.origin)
            XCTAssertEqual(features.supportsAlarmMemberAccess, supported, "HTTP \(status) \(body)")
            let memberProbes = transport.records.filter { $0.contract == "0.103.0" }
            XCTAssertEqual(memberProbes.count, 1)
            XCTAssertTrue(memberProbes.allSatisfy {
                $0.path == "/api/auth/features" && $0.method == .get && $0.authorization == nil && $0.cookie == nil
            })
        }
    }

    func testPushOnlyRecognizesHestiaRefusalsAndChecksAnEmptyLegacy404() async throws {
        let transport = AlarmTransport()
        let client = APIClient(transport: transport)
        let registration = AlarmPushRegistration(installID: AlarmFixture.installID, token: AlarmFixture.apnsHex,
                                                 environment: .production, registrationID: AlarmFixture.registrationID)
        for (status, type, body, features, expected) in [
            (403, "text/html", "<html>Denied</html>", nil, AlarmAPIError.transient),
            (403, "application/json", #"{"error":"forbidden"}"#, nil, .transient),
            (403, "application/json; charset=utf-8", #"{"ok":false,"error":"auth_forbidden"}"#, nil, .forbidden),
            (404, "text/html", "<html>Not found</html>", nil, .transient),
            (404, "application/json", #"{"ok":false,"error":"auth_not_found"}"#, nil, .unavailable),
            (404, nil, "", AlarmFixture.modernFeaturesJSON, .transient),
            (404, nil, "", AlarmFixture.legacyFeaturesJSON, .unavailable),
            (404, nil, "", AlarmFixture.modernFeaturesJSON.replacingOccurrences(of: #","budget_delegated_read":false"#,
                                                                                with: ""), .transient),
            (404, nil, "", nil, .transient),
            (400, "application/json", #"{"ok":false,"error":"contract_version_invalid"}"#, nil, .pushRegistrationUnsupported),
            (503, "application/json", #"{"ok":false,"error":"alarm_push_unavailable"}"#, nil, .transient),
        ] {
            transport.status = status
            transport.contentType = type
            transport.json = body
            transport.featuresJSON = features
            do {
                try await client.registerAlarmPush(registration, at: AlarmFixture.target)
                XCTFail("Expected failure for HTTP \(status)")
            } catch let error as AlarmAPIError {
                XCTAssertEqual(error, expected, "HTTP \(status) \(body)")
            }
        }
        XCTAssertTrue(transport.records.filter { $0.path == "/api/auth/features" }.allSatisfy { $0.contract == "0.91.0" })
    }

    func testAckAllAndEventPagesUse0103() async throws {
        let transport = AlarmTransport()
        let client = APIClient(transport: transport)
        transport.json = #"{"ok":true,"acknowledged":2}"#
        let acknowledged = try await client.acknowledgeAllAlarmEvents(through: "e2", at: AlarmFixture.target)
        XCTAssertEqual(acknowledged, 2)
        transport.json = """
        {"events":[{"id":"e2","node":7,"kind":"door","occurred_at":1,"state":"fired","fire_at":2},
                   {"id":"e1","node":7,"kind":"door","occurred_at":0,"state":"fired"}],"next_cursor":null}
        """
        let page = try await client.alarmEvents(cursor: nil, limit: 50, at: AlarmFixture.target)
        XCTAssertEqual(page.events.map(\.fireAt), [2, nil])
        XCTAssertEqual(transport.records.map(\.contract), ["0.103.0", "0.103.0"])
        XCTAssertEqual(transport.records.first?.path, "/api/alarm/events/ack-all")
        XCTAssertEqual(transport.records.first?.method, .post)
        XCTAssertEqual(transport.records.first?.body, ["through": "e2"])
        XCTAssertTrue(transport.records.allSatisfy { $0.authorization == "Bearer \(AlarmFixture.sessionToken)" })
    }

    func testAckAllMapsHTTPFailuresAndRetryAfter() async throws {
        let transport = AlarmTransport()
        let client = APIClient(transport: transport)
        let cases: [(Int, String, String?, AlarmAPIError)] = [
            (400, "alarm_invalid_request", nil, .rejected),
            (400, "contract_version_invalid", nil, .ackAllUnsupported),
            (401, "auth_unauthenticated", nil, .unauthorized),
            (403, "auth_forbidden", nil, .forbidden),
            (404, "alarm_event_missing", nil, .notFound),
            (404, "", nil, .ackAllUnsupported),
            (405, "", nil, .ackAllUnsupported),
            (409, "alarm_event_not_fired", nil, .conflict),
            (429, "alarm_rate_limited", "12", .rateLimited(retryAfter: 12)),
            (503, "alarm_unavailable", nil, .transient),
        ]
        for (status, code, retryAfter, expected) in cases {
            transport.status = status
            transport.json = code.isEmpty ? "" : #"{"ok":false,"error":"\#(code)"}"#
            transport.retryAfter = retryAfter
            do {
                _ = try await client.acknowledgeAllAlarmEvents(through: "e2", at: AlarmFixture.target)
                XCTFail("Expected failure for HTTP \(status)")
            } catch let error as AlarmAPIError {
                XCTAssertEqual(error, expected, "HTTP \(status)")
            }
        }
    }

    func testPushRegistrationUsesTheSessionBearerAndThePushContract() async throws {
        let transport = AlarmTransport()
        let client = APIClient(transport: transport)
        let registration = AlarmPushRegistration(installID: AlarmFixture.installID, token: AlarmFixture.apnsHex,
                                                 environment: .production)
        try await client.registerAlarmPush(registration, at: AlarmFixture.target)
        var modern = registration
        modern.registrationID = AlarmFixture.registrationID
        try await client.registerAlarmPush(modern, at: AlarmFixture.target)
        try await client.unregisterAlarmPush(installID: AlarmFixture.installID, registrationID: modern.registrationID,
                                             at: AlarmFixture.target)
        let records = transport.records
        XCTAssertEqual(records.map(\.method), [.post, .post, .delete])
        XCTAssertTrue(records.allSatisfy { $0.path == "/api/alarm/push-token" })
        XCTAssertTrue(records.allSatisfy { $0.authorization == "Bearer \(AlarmFixture.sessionToken)" && $0.cookie == nil })
        XCTAssertEqual(records.map(\.contract), ["0.91.0", "0.102.0", "0.102.0"])
        XCTAssertEqual(records[0].body, ["device_install_id": AlarmFixture.installID, "provider": "apns",
                                         "token": AlarmFixture.apnsHex, "env": "production"])
        XCTAssertEqual(records[1].body["registration_id"], AlarmFixture.registrationID)
        XCTAssertEqual(records[2].body, ["device_install_id": AlarmFixture.installID,
                                         "registration_id": AlarmFixture.registrationID])
    }

    func testScreenRequestsCarryTheirContractHeaderAndDecode() async throws {
        let transport = AlarmTransport()
        let client = APIClient(transport: transport)
        transport.json = AlarmFixture.statusJSON
        let status = try await client.alarmStatus(at: AlarmFixture.target)
        XCTAssertEqual(status.household, .occupied)
        transport.json = #"{"events":[],"next_cursor":"c2"}"#
        let page = try await client.alarmEvents(cursor: "c1", limit: 50, at: AlarmFixture.target)
        XCTAssertEqual(page.nextCursor, "c2")
        transport.json = #"{"ok":true,"mode":"armed","effective_armed":true,"household":"empty"}"#
        let mode = try await client.setAlarmMode(.armed, at: AlarmFixture.target)
        XCTAssertEqual(mode.household, .empty)
        transport.json = #"{"ok":true,"event":{"id":"e1","node":7,"kind":"door","occurred_at":1,"state":"fired","acked_by":"owner","acked_at":2}}"#
        let acked = try await client.acknowledgeAlarmEvent(id: "e1", at: AlarmFixture.target)
        XCTAssertTrue(acked.isAcknowledged)

        let records = transport.records
        XCTAssertEqual(records.map(\.path), ["/api/alarm/status", "/api/alarm/events?limit=50&cursor=c1",
                                             "/api/alarm/mode", "/api/alarm/events/ack"])
        XCTAssertEqual(records.map(\.method), [.get, .get, .put, .post])
        XCTAssertEqual(records.map(\.contract), ["0.104.0", "0.103.0", nil, nil],
                       "The status asks for the members that don't count, the event list for fire_at")
        XCTAssertTrue(records.allSatisfy { $0.cookie == nil })
        XCTAssertEqual(records[2].body, ["mode": "armed"])
        XCTAssertEqual(records[3].body, ["id": "e1"])
    }

    func testLeavingAMemberOutSendsTheChoiceAndChecksTheAnswer() async throws {
        let bodies = Locked<[String]>([])
        let transport = AlarmTransport()
        transport.onBody = { data in bodies.withLock { $0.append(String(decoding: data, as: UTF8.self)) } }
        let client = APIClient(transport: transport)
        let choice = AlarmLeaveOut(username: "gone", leftOut: true)
        transport.json = #"{"ok":true,"username":"gone","left_out":true,"effective_armed":true}"#
        let isArmed = try await client.leaveAlarmMemberOut(choice, at: AlarmFixture.target)
        XCTAssertTrue(isArmed)
        let record = try XCTUnwrap(transport.records.first)
        XCTAssertEqual(record.method, .post)
        XCTAssertEqual(record.path, "/api/alarm/members/leave-out")
        XCTAssertEqual(record.contract, "0.104.0")
        XCTAssertEqual(record.authorization, "Bearer \(AlarmFixture.sessionToken)")
        let sent = try XCTUnwrap(bodies.withLock { $0.first })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? NSDictionary,
                       ["username": "gone", "left_out": true])

        for answer in [#"{"ok":true,"username":"other","left_out":true,"effective_armed":false}"#,
                       #"{"ok":true,"username":"gone","left_out":false,"effective_armed":false}"#,
                       #"{"ok":false,"username":"gone","left_out":true,"effective_armed":false}"#, "{}"] {
            transport.json = answer
            await assertLeaveOut(client, choice, throws: .transient, answer)
        }
        let refusals: [(Int, String, AlarmAPIError)] = [
            (400, "contract_version_invalid", .unavailable), (400, "alarm_invalid_request", .rejected),
            (401, "auth_required", .unauthorized), (403, "permission_denied", .forbidden),
            (404, "not_found", .unavailable), (404, "alarm_member_missing", .notFound),
            (409, "alarm_member_counted", .conflict), (409, "alarm_member_never_counted", .conflict),
            (503, "unavailable", .transient),
        ]
        for (status, error, expected) in refusals {
            transport.status = status
            transport.json = #"{"ok":false,"error":"\#(error)"}"#
            await assertLeaveOut(client, choice, throws: expected, "\(status) \(error)")
        }
        transport.status = 429
        transport.retryAfter = "7"
        await assertLeaveOut(client, choice, throws: .rateLimited(retryAfter: 7), "429")
    }

    private func assertLeaveOut(_ client: APIClient, _ choice: AlarmLeaveOut, throws expected: AlarmAPIError,
                                _ message: String, line: UInt = #line) async {
        do {
            _ = try await client.leaveAlarmMemberOut(choice, at: AlarmFixture.target)
            XCTFail("Should throw: \(message)", line: line)
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, expected, message, line: line)
        }
    }

    func testFailuresMapBeforeDecoding() async throws {
        let cases: [(Int, String, String?, AlarmAPIError)] = [
            (400, #"{"ok":false,"error":"contract_version_invalid"}"#, nil, .unavailable),
            (400, #"{"ok":false,"error":"alarm_invalid_request"}"#, nil, .rejected),
            (401, "{}", nil, .unauthorized),
            (403, "{}", nil, .forbidden),
            (404, "{}", nil, .unavailable),
            (404, #"{"ok":false,"error":"alarm_event_missing"}"#, nil, .notFound),
            (409, "{}", nil, .conflict),
            (413, "{}", nil, .rejected),
            (429, "{}", "7", .rateLimited(retryAfter: 7)),
            (503, "{}", nil, .transient),
        ]
        for (status, json, retryAfter, expected) in cases {
            let transport = AlarmTransport()
            transport.status = status
            transport.json = json
            transport.retryAfter = retryAfter
            let client = APIClient(transport: transport)
            do {
                _ = try await client.acknowledgeAlarmEvent(id: "e1", at: AlarmFixture.target)
                XCTFail("\(status) should throw")
            } catch {
                XCTAssertEqual(error as? AlarmAPIError, expected, "\(status) \(json)")
            }
        }
    }

    func testARequestIsRefusedAtAnotherOriginOrWithoutABearer() async throws {
        let transport = AlarmTransport()
        let client = APIClient(transport: transport)
        let middleware = AlarmSessionMiddleware(target: AlarmFixture.target)
        do {
            _ = try await middleware.intercept(HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/api/alarm/status"),
                                               body: nil, baseURL: AlarmFixture.otherOrigin, operationID: "getAlarmStatus") { _, _, _ in
                XCTFail("Must not send")
                return (HTTPResponse(status: .ok), nil)
            }
            XCTFail("Should throw")
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, .unauthorized)
        }
        do {
            _ = try await client.alarmStatus(at: AlarmSessionTarget(origin: AlarmFixture.origin, token: ""))
            XCTFail("Should throw")
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, .unauthorized)
        }
        XCTAssertTrue(transport.records.isEmpty)
    }
}

// MARK: - App

/// A presence opt-in whose writes can be made to fail.
@MainActor
final class WritablePresenceStore: PresenceHomeStoring {
    private(set) var record = PresenceDeviceRecord()
    var failWrites = false
    var failHomeSave = false
    private var home: HomeLocation?

    func update(_ change: (inout PresenceDeviceRecord) -> Void) -> Bool {
        guard !failWrites else { return false }
        change(&record)
        return true
    }
    func clearConsent() -> Bool {
        guard !failWrites else { return false }
        record = PresenceDeviceRecord()
        return true
    }
    func loadHome() -> HomeLocation? { home }
    func saveHome(_ home: HomeLocation) throws {
        guard !failHomeSave else { throw DevicePairingError.storage }
        self.home = home
    }
    func clearHome() { home = nil }
}

@MainActor
private final class CountingPresenceLocation: PresenceLocationProviding {
    let authorization = PresenceLocationAuthorization.always
    var fix: Result<HomeLocation, Error> = .failure(PresenceLocationError.unavailable)
    private(set) var monitoredHome: HomeLocation?
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?
    private(set) var stateRequests = 0
    func requestWhenInUse() {}
    func requestAlways() {}
    func currentLocation() async throws -> HomeLocation { try fix.get() }
    func startMonitoring(home: HomeLocation, radius: Double) { monitoredHome = home }
    func stopMonitoring() { monitoredHome = nil }
    func requestState() { stateRequests += 1 }
}

@MainActor
final class AlarmAppTests: XCTestCase {
    private struct Harness {
        let app: AppState
        let api: AlarmAPIStub
        let seam: FakeNotificationSeam
        let log: CallLog
        let mock: MockHestiaAPI
    }

    private func makeHarness(capabilities: Capabilities?, features: ServerFeatures = AlarmFixture.memberAccessFeatures,
                             presence: PresenceReporter? = nil, tokens: MemoryDeviceTokenStore = MemoryDeviceTokenStore(nil),
                             pairingAPI: any DevicePairingAPI = HeldRevocationAPI(),
                             events: @escaping @Sendable (SSESessionSnapshot) -> AsyncStream<EventStream.Event> = { _ in
                                 AsyncStream { $0.finish() } },
                             discovery: Bool = false,
                             pushStore: MemoryAlarmPushStore? = nil,
                             connect: Bool = true,
                             pushSleep: @escaping @Sendable (Duration) async throws -> Void = {
                                 try await Task.sleep(for: $0) }) async throws -> Harness {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.alarm.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: AlarmFixture.origin, actor: capabilities?.user ?? "owner",
                                        token: AlarmFixture.sessionToken)
        let log = CallLog()
        let api = AlarmAPIStub(log: log)
        let seam = FakeNotificationSeam(log: log)
        let push = AlarmPushRegistrar(api: api, permission: seam, registering: seam,
                                      store: pushStore ?? MemoryAlarmPushStore(installID: AlarmFixture.installID), environment: .sandbox,
                                      sleep: pushSleep)
        let mock = MockHestiaAPI()
        await mock.setFeatures(features)
        if let capabilities { await mock.setCapabilities(capabilities) }
        if discovery {
            await mock.setDiscovery(.init(
                devices: .init(additionalProperties: [:]),
                globals: .init(cribTemp: 21, outdoorHumidity: 50, outdoorTemp: 10),
                irButtons: [],
                klima: .init(file: "k.ir", powerOn: .init(additionalProperties: ["cool": [18]]), presets: ["off"]),
                klimaState: .init(mode: "cool", power: false, temp: 20),
                mode: "standalone",
                ruleVocab: .init(cmpOps: [], conditionTypes: [], frameActionOps: [], modes: [],
                                 presenceEvents: [], stateFields: .init(), sunEvents: [], triggerTypes: []),
                summary: .init(confirmed: 0, total: 0, unknown: 0),
                targetMode: "standalone"
            ))
        }
        let pairing = ReceiptPairing(api: pairingAPI, store: tokens, serverURL: { AlarmFixture.origin })
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: events,
                           presence: presence, alarmAPI: api, alarmPush: push)
        if connect { await app.connect() }
        return Harness(app: app, api: api, seam: seam, log: log, mock: mock)
    }

    private func enablePush(_ harness: Harness) async throws {
        await harness.app.setAlarmPushEnabled(true)
        harness.app.handleAlarmPush(.registered(AlarmFixture.apnsToken))
        try await waitUntil("registered") { await harness.api.registeredTokens == [AlarmFixture.apnsHex] }
    }

    private func registerPushForRouting(_ harness: Harness) async throws -> String {
        try await enablePush(harness)
        let requests = await harness.api.registrations
        let id = try XCTUnwrap(requests.first?.0.registrationID)
        try await waitUntil("current registration accepts the alert") {
            harness.app.alarmPush.acceptsAlert(registrationID: id, at: AlarmFixture.origin)
        }
        return id
    }

    func testAlarmPermissionMatrix() async throws {
        let cases: [(name: String, grants: Set<Permission>, view: Bool, control: Bool, devices: Bool)] = [
            ("none", [], false, false, false),
            ("view only", [.alarmView], true, false, false),
            ("control without view", [.alarmControl], false, false, false),
            ("view and control", [.alarmView, .alarmControl], true, true, false),
            ("manager without alarm grants", [.systemManageUsers], false, false, false),
            ("manager with view only", [.alarmView, .systemManageUsers], true, false, false),
            ("manager with alarm grants", [.alarmView, .alarmControl, .systemManageUsers], true, true, true),
        ]
        for (name, grants, canView, canControl, managesDevices) in cases {
            let harness = try await makeHarness(capabilities: .init(user: "owner", installation: grants))
            let app = harness.app
            XCTAssertEqual(app.phase, .ready, name)
            XCTAssertEqual(app.canViewAlarm, canView, name)
            XCTAssertEqual(app.canControlAlarm, canControl, name)
            XCTAssertEqual(app.showsAlarmPushSettings, canView, name)
            XCTAssertEqual(app.showsAwayAlarmSettings, canView, name)
            if canView {
                try await enablePush(harness)
            } else {
                await app.setAlarmPushEnabled(true)
                XCTAssertEqual(harness.seam.permissionRequests, 0, name)
            }

            let screen = app.makeAlarmStore()
            XCTAssertEqual(screen != nil, canView, name)
            if let screen {
                await screen.load()
                XCTAssertNotNil(screen.status, name)
                let event = try XCTUnwrap(screen.events.first)
                XCTAssertEqual(screen.canControl, canControl, name)
                await screen.setMode(.armed)
                await screen.acknowledge(event)

                XCTAssertEqual(screen.showsPresenceDevices, managesDevices, name)
                let devices = try XCTUnwrap(screen.devices)
                XCTAssertEqual(devices.canManage, managesDevices, name)
                await devices.load()
                let device = AlarmDevicesAPIStub.device("test-phone")
                devices.requestRemoval(device)
                XCTAssertEqual(devices.isConfirmingRemoval, managesDevices, name)
                await devices.confirmRemoval(device)?.value
            }
            XCTAssertEqual(harness.log.count("PUT mode"), canControl ? 1 : 0, name)
            XCTAssertEqual(harness.log.count("POST ack"), canControl ? 1 : 0, name)
            XCTAssertEqual(harness.log.count("POST push"), canView ? 1 : 0, name)
            XCTAssertEqual(harness.log.count("GET devices"), managesDevices ? 2 : 0, name)
            XCTAssertEqual(harness.log.count("POST unenroll"), managesDevices ? 1 : 0, name)
            app.closeAlarm()
        }
    }

    func testARefusedModeChangeKeepsTheScreenWhileTheGrantsStand() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app
        let store = try XCTUnwrap(app.makeAlarmStore())
        await store.load()
        await harness.api.setModeError(.forbidden)
        let before = await harness.mock.capabilityRequests.count
        await store.setMode(.armed)
        try await waitUntil("grants rechecked") { await harness.mock.capabilityRequests.count > before }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.failure, .modeRefused)
        XCTAssertNotNil(store.status, "A refused write hides nothing")
        XCTAssertFalse(store.isCleared)
        XCTAssertTrue(store.canControl)
        XCTAssertNil(app.notice)
    }

    func testARefusalThatFollowsLostControlDisablesTheControls() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app
        let store = try XCTUnwrap(app.makeAlarmStore())
        await store.load()
        await harness.api.setAckError(.forbidden)
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true))
        await store.acknowledge(AlarmFixture.event("e1"))
        try await waitUntil("control removed") { !store.canControl }
        XCTAssertFalse(store.isCleared)
        XCTAssertEqual(store.failure, .acknowledgeRefused)
        XCTAssertNil(store.confirmMode(.armed))
        XCTAssertNil(app.notice)
    }

    func testRefusalsDuringACheckAreFollowedByExactlyOneFreshCheck() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let store = try XCTUnwrap(harness.app.makeAlarmStore())
        await store.load()
        await harness.api.setModeError(.forbidden)
        let before = await harness.mock.capabilityRequests.count
        await harness.mock.setHoldCapabilities()
        await store.setMode(.armed)
        try await waitUntil("check held") { await harness.mock.isCapabilitiesHeld }
        // The held check still answers with the old grants.
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true))
        await store.setMode(.armed)
        await store.setMode(.armed)
        XCTAssertTrue(store.canControl)
        await harness.mock.releaseCapabilities()
        try await waitUntil("control removed") { !store.canControl }
        try await Task.sleep(for: .milliseconds(50))
        let requests = await harness.mock.capabilityRequests.count
        XCTAssertEqual(requests, before + 2)
        XCTAssertFalse(store.isCleared)
    }

    func testANewerCheckAnswersAQueuedRefusal() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app
        let store = try XCTUnwrap(app.makeAlarmStore())
        await store.load()
        let before = await harness.mock.capabilityRequests.count
        await harness.mock.setHoldCapabilities()
        await harness.api.setStatus(.failure(.forbidden))
        await store.load()
        try await waitUntil("check held") { await harness.mock.isCapabilitiesHeld }
        await store.load()
        await harness.api.setStatus(.success(AlarmFixture.status()))

        app.enterForeground()
        try await waitUntil("shown after the newer check") { store.status != nil }
        let held = await harness.mock.isCapabilitiesHeld
        XCTAssertTrue(held, "The superseded check is still out")
        await harness.mock.releaseCapabilities()
        try await Task.sleep(for: .milliseconds(50))
        let requests = await harness.mock.capabilityRequests.count
        XCTAssertEqual(requests, before + 2)
        app.enterBackground()
    }

    func testARefusedReadHidesTheDataWhileTheCheckRuns() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let store = try XCTUnwrap(harness.app.makeAlarmStore())
        await store.load()
        await harness.mock.setHoldCapabilities()
        await harness.api.setStatus(.failure(.forbidden))
        await store.load()
        try await waitUntil("check held") { await harness.mock.isCapabilitiesHeld }
        XCTAssertNil(store.status)
        XCTAssertEqual(store.events, [])
        XCTAssertFalse(store.canControl)
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertFalse(store.isCleared)
        await harness.api.setStatus(.success(AlarmFixture.status()))
        await harness.mock.releaseCapabilities()
        try await waitUntil("shown again") { store.status != nil }
        XCTAssertTrue(store.canControl)
        XCTAssertNil(store.failure)
    }

    func testARefusedReadStaysHiddenWhenTheCheckFails() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let store = try XCTUnwrap(harness.app.makeAlarmStore())
        await store.load()
        let before = await harness.mock.capabilityRequests.count
        await harness.mock.setCapabilitiesError(.http(503))
        await harness.api.setStatus(.failure(.forbidden))
        await store.load()
        try await waitUntil("check sent") { await harness.mock.capabilityRequests.count > before }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(store.status)
        XCTAssertFalse(store.canControl)
        XCTAssertFalse(store.isCleared)

        // hestia answers the read again, but the grants are still unknown.
        await harness.api.setStatus(.success(AlarmFixture.status()))
        await store.load()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(store.status)
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true, control: true))
        await store.load()
        try await waitUntil("shown again") { store.status != nil }
        XCTAssertTrue(store.canControl)
    }

    func testAForegroundCheckKeepsTheExplanationOfLostAccess() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app
        let store = try XCTUnwrap(app.makeAlarmStore())
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: false))
        await app.refresh()
        XCTAssertTrue(store.isCleared)
        XCTAssertEqual(app.notice, .forbidden)
        await harness.mock.setSceneError(.http(400))
        await app.allLights(on: true)
        XCTAssertEqual(app.notice, .forbidden, "A refused command must not hide it")
        let before = await harness.mock.capabilityRequests.count
        app.enterForeground()
        try await waitUntil("checked") { await harness.mock.capabilityRequests.count > before }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(app.notice, .forbidden)
        await app.refresh()
        XCTAssertNil(app.notice, "A pull to refresh clears it")
        app.enterBackground()
    }

    func testLostAlarmAccessClosesTheScreenWithAnExplanation() async throws {
        // Found out by a refused write, by a refused read, and by a pull to refresh without any refusal.
        for trigger in ["write", "read", "refresh"] {
            let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
            let app = harness.app
            let store = try XCTUnwrap(app.makeAlarmStore())
            await store.load()
            await harness.mock.setCapabilities(AlarmFixture.capabilities(view: false))
            switch trigger {
            case "write":
                await harness.api.setModeError(.forbidden)
                await store.setMode(.armed)
            case "read":
                await harness.api.setStatus(.failure(.forbidden))
                await store.load()
            default:
                await app.refresh()
            }
            try await waitUntil("closed after a \(trigger)") { store.isCleared }
            XCTAssertEqual(app.notice, .forbidden, trigger)
            XCTAssertEqual(app.phase, .ready, trigger)
        }
    }

    func testWithoutAlarmViewEverythingIsHidden() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: false, control: true))
        let app = harness.app
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertFalse(app.showsAwayAlarmSettings)
        XCTAssertNil(app.makeAlarmStore())
        await app.setAlarmPushEnabled(true)
        XCTAssertEqual(harness.seam.permissionRequests, 0)
        app.handleAlarmPush(.opened(registrationID: nil))
        XCTAssertNil(app.takePendingAlarmScreen(), "A tap without alarm.view opens nothing")
        XCTAssertFalse(app.pendingAlarmScreen)
    }

    func testOlderServerRefusesMemberWithoutLoopingOrSigningOut() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, control: true), features: AlarmFixture.olderServerFeatures
        )
        let app = harness.app
        let clock = PollClock()
        let screen = try XCTUnwrap(app.makeAlarmStore(pollSleep: clock.sleep))
        try await enablePush(harness)
        await screen.load()
        let finished = Locked(false)
        let visible = Task {
            await screen.refreshWhileVisible()
            finished.withLock { $0 = true }
        }
        defer { visible.cancel() }
        try await waitUntil("the open screen waiting for its first poll") { clock.sleeps.count == 1 }

        // The server revokes user management. A poll gets a 403 and the capability recheck closes the sheet.
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true, manager: false))
        await harness.mock.setHoldCapabilities()
        await harness.api.setStatus(.failure(.forbidden))
        let checks = await harness.mock.capabilityRequests.count
        clock.tick()
        do {
            try await waitUntil("the denied poll waiting for its recheck and next tick") {
                let checking = await harness.mock.isCapabilitiesHeld
                return checking && clock.sleeps.count == 2
            }
        } catch {
            await harness.mock.releaseCapabilities()
            throw error
        }
        await harness.mock.releaseCapabilities()
        try await waitUntil("the denied poll closing the alarm") { screen.isCleared }

        let calls = harness.log.all
        for _ in 0..<3 { clock.tick() }
        try await waitUntil("the visible refresh loop exiting") { finished.withLock { $0 } }

        XCTAssertNil(screen.status)
        XCTAssertTrue(screen.events.isEmpty)
        XCTAssertEqual(app.notice, .forbidden)
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertTrue(app.alarmPush.isEnabled, "alarm.view is still in the list")
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertEqual(harness.log.count("GET status"), 2)
        XCTAssertEqual(harness.log.all, calls)
        XCTAssertEqual(clock.sleeps, [.seconds(30), .seconds(30)])
        let finalChecks = await harness.mock.capabilityRequests.count
        XCTAssertEqual(finalChecks, checks + 1)
        XCTAssertEqual(app.phase, .ready)
        let logouts = await harness.mock.logoutCredentials
        XCTAssertTrue(logouts.isEmpty)
    }

    func testOlderServerHidesTheAlarmFromAMemberWithOnlyAlarmView() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member"),
            features: AlarmFixture.olderServerFeatures
        )
        let app = harness.app
        let clock = PollClock()
        XCTAssertEqual(app.phase, .ready)
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertNil(app.makeAlarmStore(pollSleep: clock.sleep))
        await app.setAlarmPushEnabled(true)
        XCTAssertEqual(harness.seam.permissionRequests, 0)
        XCTAssertTrue(clock.sleeps.isEmpty)
        XCTAssertTrue(harness.log.all.isEmpty)
    }

    func testMemberOnContract0103CanReadTheAlarmAndEnablePushWithOnlyAlarmView() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member")
        )
        let app = harness.app
        XCTAssertTrue(app.canViewAlarm)
        XCTAssertTrue(app.showsAlarmPushSettings)
        try await enablePush(harness)
        let screen = try XCTUnwrap(app.makeAlarmStore())
        await screen.load()
        XCTAssertNotNil(screen.status)
        XCTAssertEqual(screen.events.map(\.id), ["e1"])
        XCTAssertFalse(screen.canControl)
        XCTAssertFalse(screen.showsPresenceDevices)
    }

    func testAdminOnContract0103KeepsAlarmAndPushAfterLosingUserManagement() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app
        try await enablePush(harness)
        let screen = try XCTUnwrap(app.makeAlarmStore())
        XCTAssertTrue(screen.canControl)
        XCTAssertTrue(screen.showsPresenceDevices)

        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true, control: true, manager: false))
        await app.refresh()

        XCTAssertFalse(screen.isCleared)
        XCTAssertTrue(screen.canControl)
        XCTAssertFalse(screen.showsPresenceDevices)
        XCTAssertTrue(app.showsAlarmPushSettings)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 0)
    }

    func testFailedAlarmProbeKeepsMemberScreenAndPush() async throws {
        let pushStore = MemoryAlarmPushStore(installID: AlarmFixture.installID)
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, control: true, manager: false, user: "member"),
            pushStore: pushStore
        )
        let app = harness.app
        let screen = try XCTUnwrap(app.makeAlarmStore())
        await screen.load()
        XCTAssertTrue(screen.canAcknowledgeAll)
        try await enablePush(harness)
        await app.alarmPush.joinPendingWrites()?.value
        let fingerprint = try XCTUnwrap(pushStore.registeredFingerprint)
        let api = APIClient(transport: StubTransport { request in
            if request.headerFields[AlarmFixture.contractHeader] == AlarmContract.memberAccessProbeVersion {
                return (503, nil)
            }
            return (200, Data(#"{"auth_contract":2,"features":["capabilities"],"qr_origin":null}"#.utf8))
        })
        let probed = try await api.probeFeatures(on: AlarmFixture.origin)
        XCTAssertNil(probed.supportsAlarmMemberAccess)
        await harness.mock.setFeatures(probed)
        await app.refresh()

        XCTAssertEqual(app.serverFeatures?.supportsAlarmMemberAccess, true)
        XCTAssertFalse(screen.isCleared)
        XCTAssertNotNil(screen.status)
        XCTAssertTrue(screen.canAcknowledgeAll)
        XCTAssertTrue(app.showsAlarmPushSettings)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertTrue(pushStore.isEnabled)
        XCTAssertEqual(pushStore.registeredFingerprint, fingerprint)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertEqual(harness.log.count("DELETE push"), 0)
    }

    func testUnknownAlarmContractOnLaunchPreservesStoredPushOptIn() async throws {
        let pushStore = MemoryAlarmPushStore(installID: AlarmFixture.installID)
        pushStore.isEnabled = true
        pushStore.registeredFingerprint = "fixture-fingerprint"
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member"),
            features: AlarmFixture.unknownServerFeatures, pushStore: pushStore
        )
        let app = harness.app
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertNil(app.makeAlarmStore())
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertTrue(pushStore.isEnabled)
        XCTAssertEqual(pushStore.registeredFingerprint, "fixture-fingerprint")
        XCTAssertTrue(harness.log.all.isEmpty)
    }

    func testReplacementSessionDoesNotInheritAlarmContractConfirmation() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member")
        )
        let app = harness.app
        XCTAssertTrue(app.canViewAlarm)
        try await enablePush(harness)
        await harness.mock.setFeatures(AlarmFixture.unknownServerFeatures)
        await app.login(user: "member", password: "fake-password")

        XCTAssertEqual(app.phase, .ready)
        XCTAssertNil(app.serverFeatures?.supportsAlarmMemberAccess)
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 0)
    }

    func testLateProbeCannotEnableAckAllAfterSessionChanges() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, control: true), features: AlarmFixture.unknownServerFeatures
        )
        let app = harness.app
        let oldScreen = try XCTUnwrap(app.makeAlarmStore())
        await oldScreen.load()
        XCTAssertFalse(oldScreen.canAcknowledgeAll)

        await harness.mock.setFeatures(AlarmFixture.memberAccessFeatures)
        await harness.mock.setHoldProbe()
        let refresh = Task { await app.refresh() }
        do {
            try await waitUntil("held alarm features probe") { await harness.mock.isProbeHeld }
        } catch {
            await harness.mock.releaseProbe()
            await refresh.value
            throw error
        }

        await harness.mock.setFeatures(AlarmFixture.unknownServerFeatures)
        await app.login(user: "owner", password: "fake-password")
        await harness.mock.releaseProbe()
        await refresh.value

        let newScreen = try XCTUnwrap(app.makeAlarmStore())
        await newScreen.load()
        XCTAssertTrue(oldScreen.isCleared)
        XCTAssertNil(app.serverFeatures?.supportsAlarmMemberAccess)
        XCTAssertTrue(newScreen.canControl)
        XCTAssertFalse(newScreen.canAcknowledgeAll)
    }

    func testAlarmContractRollbackDiscardsInFlightCursorAndBulkConfirmation() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let screen = try XCTUnwrap(harness.app.makeAlarmStore())
        await harness.api.setPage(.init(events: [AlarmFixture.event("first")], nextCursor: "modern"), cursor: nil)
        await harness.api.setPage(.init(events: [AlarmFixture.event("stale")], nextCursor: nil), cursor: "modern")
        await screen.load()
        screen.requestAcknowledgeAll()
        let confirmation = try XCTUnwrap(screen.pendingAckAll)
        await harness.api.holdEvents(at: "modern")
        let loadMore = Task { await screen.loadMore() }
        do {
            try await waitUntil("held modern cursor") { await harness.api.eventsGate.isWaiting }
            await harness.api.setPage(.init(events: [AlarmFixture.event("legacy")], nextCursor: nil), cursor: nil)
            await harness.mock.setFeatures(AlarmFixture.olderServerFeatures)
            await harness.app.refresh()
            try await waitUntil("legacy events reloaded") { screen.events.map(\.id) == ["legacy"] }
        } catch {
            await harness.api.eventsGate.release()
            await loadMore.value
            throw error
        }
        await harness.api.eventsGate.release()
        await loadMore.value

        XCTAssertTrue(screen.canControl)
        XCTAssertFalse(screen.canAcknowledgeAll)
        XCTAssertNil(screen.pendingAckAll)
        XCTAssertNil(screen.confirmAcknowledgeAll(confirmation))
        XCTAssertEqual(screen.events.map(\.id), ["legacy"])
        XCTAssertNil(screen.nextCursor)
    }

    func testServerRollbackRevokesMemberAccessBeforeTheCapabilityCheckReturns() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member")
        )
        let app = harness.app
        let screen = try XCTUnwrap(app.makeAlarmStore())
        try await enablePush(harness)
        await harness.mock.setFeatures(AlarmFixture.olderServerFeatures)
        await harness.mock.setHoldCapabilities()
        let rollback = Task { await app.refresh() }
        do {
            try await waitUntil("the rollback's held capability check") { await harness.mock.isCapabilitiesHeld }
        } catch {
            await harness.mock.releaseCapabilities()
            await rollback.value
            throw error
        }

        XCTAssertTrue(screen.isCleared)
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertTrue(app.alarmPush.isEnabled)

        await harness.mock.setFeatures(AlarmFixture.memberAccessFeatures)
        await app.refresh()
        await harness.mock.releaseCapabilities()
        await rollback.value

        XCTAssertTrue(app.canViewAlarm)
        XCTAssertTrue(app.showsAlarmPushSettings)
        XCTAssertTrue(app.alarmPush.isEnabled, "The rollback did not end the choice")
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertTrue(screen.isCleared)
    }

    func testConfirmedRollbackKeepsTheChoiceButSendsNothing() async throws {
        let pushStore = MemoryAlarmPushStore(installID: AlarmFixture.installID)
        pushStore.isEnabled = true
        pushStore.registeredFingerprint = "fixture-fingerprint"
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member"),
            features: AlarmFixture.unknownServerFeatures, pushStore: pushStore
        )
        let app = harness.app
        XCTAssertTrue(app.alarmPush.isEnabled)

        await harness.mock.setFeatures(AlarmFixture.olderServerFeatures)
        await harness.mock.setCapabilitiesError(.http(503))
        await app.refresh()

        XCTAssertEqual(app.phase, .ready)
        XCTAssertEqual(app.serverFeatures?.supportsAlarmMemberAccess, false)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertTrue(pushStore.isEnabled)
        XCTAssertNotNil(pushStore.registeredFingerprint)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        app.handleAlarmPush(.registered(AlarmFixture.apnsToken))
        await app.alarmPush.joinPendingWrites()?.value
        XCTAssertEqual(harness.log.count("POST push"), 0)
    }

    func testAFailedFeaturesProbeKeepsTheChoiceAndTheNextForegroundRegisters() async throws {
        let caps = AlarmFixture.capabilities(view: true)
        let harness = try await makeHarness(capabilities: caps)
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        // What APIClient returns when a proxy answers the features probe with 403 or 404: no features, and grants from the role.
        await harness.mock.setFeatures(.legacy)
        await harness.mock.setCapabilities(Capabilities.fromLegacyRole(role: "admin", user: "owner"))
        await app.refresh()
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: id)), "hestia still sends this alert")
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: AlarmFixture.registrationID)))
        app.handleAlarmPush(.registered(AlarmFixture.otherToken))
        await app.alarmPush.joinPendingWrites()?.value
        XCTAssertEqual(harness.log.count("POST push"), 1, "Nothing is sent while the access is missing")

        await harness.mock.setFeatures(AlarmFixture.memberAccessFeatures)
        await harness.mock.setCapabilities(caps)
        let registrations = harness.log.count("register")
        app.enterForeground()
        try await waitUntil("the foreground asks iOS for the token") { harness.log.count("register") > registrations }
        XCTAssertTrue(app.canViewAlarm)
        app.handleAlarmPush(.registered(AlarmFixture.otherToken))
        try await waitUntil("registered again") { await harness.api.registeredTokens.count == 2 }
        app.enterBackground()
    }

    func testAuthOffKeepsAlarmPushOptInWhileHidingForegroundAlerts() async throws {
        let caps = AlarmFixture.capabilities(view: true)
        let harness = try await makeHarness(capabilities: caps)
        let app = harness.app
        let id = try await registerPushForRouting(harness)

        // Real auth-off capabilities omit alarm.view; preserve opt-in while hiding foreground alerts.
        await harness.mock.setCapabilities(Capabilities(installation: Permission.legacyAuthOffInstallation, isAuthOff: true))
        await app.refresh()
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: id)))

        await harness.mock.setCapabilities(caps)
        await app.refresh()
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: id)))
    }

    func testAnAlertShowsWhileTheConnectionCheckHasFailed() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)

        await harness.mock.setProbeError(URLError(.notConnectedToInternet))
        await app.connect()
        XCTAssertEqual(app.phase, .failed(.offline))
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: id)))
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: AlarmFixture.registrationID)))

        await harness.mock.setFeatures(AlarmFixture.memberAccessFeatures)
        await harness.mock.setCapabilitiesError(.http(503))
        await app.connect()
        XCTAssertEqual(app.phase, .failed(.http(503)))
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: id)))
    }

    func testAlertsStayHiddenOnceHestiaListsNoAlarmView() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: false))
        await app.refresh()
        XCTAssertFalse(app.alarmPush.isEnabled)
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: id)))
    }

    func testConfirmedOlderServerKeepsAnAdministratorsPushIfTheCapabilityCheckFails() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true), features: AlarmFixture.unknownServerFeatures
        )
        let app = harness.app
        try await enablePush(harness)
        await harness.mock.setFeatures(AlarmFixture.olderServerFeatures)
        await harness.mock.setCapabilitiesError(.http(503))
        await app.refresh()

        XCTAssertTrue(app.canViewAlarm)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 0)
    }

    func testRollbackFoundByAPullKeepsTheExplanationUntilTheNextPull() async throws {
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false, user: "member")
        )
        let app = harness.app
        let screen = try XCTUnwrap(app.makeAlarmStore())
        await harness.mock.setFeatures(AlarmFixture.olderServerFeatures)
        await app.refresh()

        XCTAssertTrue(screen.isCleared)
        XCTAssertEqual(app.notice, .forbidden)

        await app.refresh()
        XCTAssertNil(app.notice)
    }

    func testOlderServerHidesTheAlarmWithoutRequests() async throws {
        let harness = try await makeHarness(capabilities: nil, features: .legacy)
        let app = harness.app
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.showsAlarmPushSettings)
        XCTAssertNil(app.makeAlarmStore())
        XCTAssertEqual(harness.log.all, [])
    }

    func testANotificationTapRoutesToTheAlarmScreen() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        XCTAssertFalse(app.alarmScreenRequestReady)
        XCTAssertNil(app.takePendingAlarmScreen())
        AlarmPushInbox.shared.attach { [weak app] in app?.handleAlarmPush($0) ?? false }
        defer { AlarmPushInbox.shared.attach { _ in false } }
        AlarmPushInbox.shared.post(.opened(registrationID: AlarmFixture.registrationID))
        XCTAssertFalse(app.alarmScreenRequestReady)
        AlarmPushInbox.shared.post(.opened(registrationID: id))
        XCTAssertTrue(app.alarmScreenRequestReady)
        XCTAssertNil(app.takePendingAlarmScreen(isCovered: true), "A receipt is open")
        XCTAssertTrue(app.alarmScreenRequestReady, "Kept until that sheet is dismissed")
        let store = try XCTUnwrap(app.takePendingAlarmScreen())
        XCTAssertFalse(app.pendingAlarmScreen)
        await store.load()
        let loads = await harness.api.statusLoads
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: AlarmFixture.registrationID)))
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: nil)))
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: id)))
        try await waitUntil("refreshed by the foreground push") { await harness.api.statusLoads > loads }
    }

    func testLegacyAlertsSurviveAppUpdateAndCapabilityHydration() async throws {
        let pushStore = MemoryAlarmPushStore()
        pushStore.isEnabled = true
        pushStore.registeredFingerprint = "legacy-fingerprint"
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true),
                                            pushStore: pushStore, connect: false)
        let app = harness.app
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: nil)), "Before session restore")
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: AlarmFixture.registrationID)))
        app.handleAlarmPush(.opened(registrationID: nil))
        XCTAssertTrue(app.pendingAlarmScreen)
        XCTAssertNil(app.takePendingAlarmScreen())

        await harness.mock.setHoldCapabilities()
        let connection = Task { await app.connect() }
        do {
            try await waitUntil("capabilities loading") { await harness.mock.isCapabilitiesHeld }
            XCTAssertFalse(app.canViewAlarm)
            XCTAssertTrue(app.handleAlarmPush(.received(registrationID: nil)))
        } catch {
            await harness.mock.releaseCapabilities()
            await connection.value
            throw error
        }
        await harness.mock.releaseCapabilities()
        await connection.value
        XCTAssertNil(pushStore.registration, "APNs has yet to deliver a token after launch")
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: nil)))
        XCTAssertNotNil(app.takePendingAlarmScreen())
    }

    func testAHeldTapIsDroppedByADenialEvenBehindASheet() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        app.handleAlarmPush(.opened(registrationID: id))
        XCTAssertFalse(app.canOpenPendingAlarmScreen(isCovered: true))
        XCTAssertTrue(app.pendingAlarmScreen)
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: false))
        await app.refresh()
        XCTAssertFalse(app.pendingAlarmScreen, "A later grant must not open it")

        app.handleAlarmPush(.opened(registrationID: id))
        XCTAssertFalse(app.canOpenPendingAlarmScreen(isCovered: true))
        XCTAssertFalse(app.pendingAlarmScreen, "Already denied: dropped before the coverage check")
    }

    func testAnExplicitForbiddenDropsAHeldTap() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        app.handleAlarmPush(.opened(registrationID: id))
        XCTAssertFalse(app.canOpenPendingAlarmScreen(isCovered: true))
        await harness.mock.setCapabilitiesError(.forbidden)
        await app.refresh()
        XCTAssertFalse(app.pendingAlarmScreen)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: id)), "Only the permission list hides an alert")
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true))
        await app.refresh()
        XCTAssertTrue(app.canViewAlarm)
        XCTAssertNil(app.takePendingAlarmScreen(), "The restored grant opens nothing")
    }

    func testATapOnTheOpenScreenKeepsAndRefreshesItsStore() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        let store = try XCTUnwrap(app.makeAlarmStore())
        await store.load()
        app.handleAlarmPush(.opened(registrationID: id))
        XCTAssertIdentical(app.takePendingAlarmScreen(), store)
        XCTAssertFalse(store.isCleared)
        try await waitUntil("refreshed") { harness.log.count("GET status") == 2 }
        app.closeAlarm()
        app.handleAlarmPush(.opened(registrationID: id))
        let reopened = try XCTUnwrap(app.takePendingAlarmScreen())
        XCTAssertFalse(reopened === store)
    }

    func testAnyPairingSheetHoldsATap() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let app = harness.app
        let id = try await registerPushForRouting(harness)
        let home = UUID()
        let settings = UUID()
        app.pairingSheetRequested(home)
        app.pairingSheetRequested(settings)
        app.pairingSheetShown(settings)
        app.handleAlarmPush(.opened(registrationID: id))
        XCTAssertNil(app.takePendingAlarmScreen())
        app.pairingSheetDismissed(home)
        XCTAssertTrue(app.isPairingSheetUp)
        XCTAssertFalse(app.canOpenPendingAlarmScreen())
        app.pairingSheetDismissed(settings)
        XCTAssertFalse(app.isPairingSheetUp)
        XCTAssertTrue(app.canOpenPendingAlarmScreen())
        XCTAssertNotNil(app.takePendingAlarmScreen())
    }

    func testAViewerWithoutIOCPollsTheOpenScreen() async throws {
        let streamOpens = Locked(0)
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, manager: false),
            events: { _ in
                streamOpens.withLock { $0 += 1 }
                return AsyncStream { $0.finish() }
            },
            discovery: true
        )
        XCTAssertFalse(harness.app.canViewIOC)
        let clock = PollClock()
        let store = try XCTUnwrap(harness.app.makeAlarmStore(pollSleep: clock.sleep))
        await store.load()
        XCTAssertEqual(store.status?.mode, .auto)
        XCTAssertEqual(store.events.map(\.id), ["e1"])
        let visible = Task { await store.refreshWhileVisible() }
        defer { visible.cancel() }
        try await waitUntil("sleeping") { clock.sleeps.count == 1 }
        XCTAssertEqual(clock.sleeps, [.seconds(30)])
        let newEvent = AlarmFixture.event("e2")
        await harness.api.setStatus(.success(AlarmFixture.status(mode: .armed, lastEvent: newEvent)))
        await harness.api.setPage(.init(events: [newEvent], nextCursor: nil), cursor: nil)
        clock.tick()
        try await waitUntil("polled") { clock.sleeps.count == 2 }
        XCTAssertEqual(store.status?.mode, .armed)
        XCTAssertEqual(store.events.map(\.id), ["e2"])
        XCTAssertEqual(harness.log.count("GET status"), 2)
        XCTAssertEqual(harness.log.count("GET events"), 2)
        XCTAssertEqual(streamOpens.withLock { $0 }, 0)
        harness.app.enterBackground()
        clock.tick()
        try await waitUntil("skipped in the background") { clock.sleeps.count == 3 }
        XCTAssertEqual(harness.log.count("GET status"), 2)
        XCTAssertEqual(harness.log.count("GET events"), 2)
        visible.cancel()
        await visible.value
    }

    func testAConnectedStreamCatchesUpAndReplacesPolling() async throws {
        let continuation = Locked<AsyncStream<EventStream.Event>.Continuation?>(nil)
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, ioc: true),
            events: { _ in
                let (stream, cont) = AsyncStream.makeStream(of: EventStream.Event.self)
                continuation.withLock { $0 = cont }
                return stream
            },
            discovery: true
        )
        let app = harness.app
        try await waitUntil("stream open") { continuation.withLock { $0 != nil } }
        let clock = PollClock()
        let store = try XCTUnwrap(app.makeAlarmStore(pollSleep: clock.sleep))
        let visible = Task { await store.refreshWhileVisible() }
        try await waitUntil("sleeping") { clock.sleeps.count == 1 }
        clock.tick()
        try await waitUntil("polled while connecting") { clock.sleeps.count == 2 }
        XCTAssertEqual(harness.log.count("GET status"), 1)
        _ = continuation.withLock { $0?.yield(.connected) }
        try await waitUntil("caught up on connect") { harness.log.count("GET status") == 2 }
        XCTAssertTrue(app.isEventStreamConnected)
        clock.tick()
        try await waitUntil("skipped") { clock.sleeps.count == 3 }
        XCTAssertEqual(harness.log.count("GET status"), 2)
        visible.cancel()
        await visible.value
        app.enterBackground()
    }

    func testARefusedScreenPollsBesideAQuietConnectedStream() async throws {
        let continuation = Locked<AsyncStream<EventStream.Event>.Continuation?>(nil)
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, control: true, ioc: true),
            events: { _ in
                let (stream, cont) = AsyncStream.makeStream(of: EventStream.Event.self)
                continuation.withLock { $0 = cont }
                return stream
            },
            discovery: true
        )
        let app = harness.app
        try await waitUntil("stream open") { continuation.withLock { $0 != nil } }
        let clock = PollClock()
        let store = try XCTUnwrap(app.makeAlarmStore(pollSleep: clock.sleep))
        let visible = Task { await store.refreshWhileVisible() }
        try await waitUntil("sleeping") { clock.sleeps.count == 1 }
        _ = continuation.withLock { $0?.yield(.connected) }
        try await waitUntil("shown") { app.isEventStreamConnected && store.status != nil && !store.isLoading }

        // The read and its one automatic retry are refused; each refusal is followed by a check.
        let reads = harness.log.count("GET status")
        let checks = await harness.mock.capabilityRequests.count
        await harness.api.setStatus(.failure(.forbidden))
        await store.load()
        try await waitUntil("retry refused and checked") { await harness.mock.capabilityRequests.count >= checks + 2 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.log.count("GET status"), reads + 2)
        XCTAssertTrue(store.isRefused)

        clock.tick()
        try await waitUntil("poll refused and checked") { await harness.mock.capabilityRequests.count >= checks + 3 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.log.count("GET status"), reads + 3, "It waits for the next poll")
        XCTAssertNil(store.status)

        await harness.api.setStatus(.success(AlarmFixture.status()))
        clock.tick()
        try await waitUntil("shown again") { store.status != nil }
        XCTAssertTrue(app.isEventStreamConnected)
        XCTAssertTrue(store.canControl)
        XCTAssertNil(store.failure)

        try await waitUntil("sleeping again") { clock.sleeps.count == 3 }
        let settled = harness.log.count("GET status")
        clock.tick()
        try await waitUntil("skipped") { clock.sleeps.count == 4 }
        XCTAssertEqual(harness.log.count("GET status"), settled, "The stream is enough again")
        visible.cancel()
        await visible.value
        app.enterBackground()
    }

    func testRegistrationAndTheTokenFlowThroughTheApp() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        try await enablePush(harness)
        harness.app.handleAlarmPush(.registrationFailed)
        XCTAssertEqual(harness.app.alarmPush.notice, .failed)
        harness.app.enterForeground()
        try await waitUntil("foreground re-register") { harness.log.count("register") >= 2 }
        harness.app.enterBackground()
    }

    func testLogoutDeletesTheRegistrationBeforeRevokingTheSession() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        try await enablePush(harness)
        await harness.api.deleteGate.arm()
        let signOut = Task { await harness.app.signOut() }
        try await waitUntil("delete in flight") { await harness.api.deleteGate.isWaiting }
        let early = await harness.mock.logoutCredentials
        XCTAssertEqual(early, [], "The session is revoked only after the push delete")
        XCTAssertEqual(harness.log.count("unregister"), 1, "APNs does not wait for the held delete")
        await harness.api.deleteGate.release()
        let signedOut = await signOut.value
        XCTAssertTrue(signedOut)
        let deletes = await harness.api.unregistrations
        XCTAssertEqual(deletes.map(\.1.origin), [AlarmFixture.origin])
        XCTAssertEqual(deletes.map(\.1.token), [AlarmFixture.sessionToken])
        let logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts.map(\.token), [AlarmFixture.sessionToken])
        XCTAssertFalse(harness.app.alarmPush.isEnabled)
    }

    func testLogoutJoinsADeleteThatWasAlreadyPending() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        try await enablePush(harness)
        await harness.api.deleteGate.arm()
        let off = Task { await harness.app.setAlarmPushEnabled(false) }
        try await waitUntil("delete in flight") { await harness.api.deleteGate.isWaiting }
        let signOut = Task { await harness.app.signOut() }
        try await waitUntil("signed out locally") { harness.app.phase == .needsAuth }
        for _ in 0..<50 { await Task.yield() }
        let early = await harness.mock.logoutCredentials
        XCTAssertEqual(early, [], "The earlier delete still needs the bearer")
        await harness.api.deleteGate.release()
        await off.value
        _ = await signOut.value
        let logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts.map(\.token), [AlarmFixture.sessionToken])
    }

    func testLogoutDoesNotWaitForeverForAStuckDelete() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true), pushSleep: { _ in })
        try await enablePush(harness)
        await harness.api.deleteGate.arm()
        let signedOut = await harness.app.signOut()
        XCTAssertTrue(signedOut)
        let logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts.map(\.token), [AlarmFixture.sessionToken])
        XCTAssertFalse(harness.app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 1, "Unregistered before sign-out ends")
        try await waitUntil("delete sent") { await harness.api.deleteGate.isWaiting }
        await harness.api.deleteGate.release()
    }

    func testAnExpiredSessionKeepsTheAPNsRegistration() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        let id = try await registerPushForRouting(harness)
        let store = try XCTUnwrap(harness.app.makeAlarmStore())
        await harness.api.setStatus(.failure(.unauthorized))
        await store.load()
        try await waitUntil("session ended") { harness.app.phase == .needsAuth }
        XCTAssertTrue(harness.app.sessionEnded, "The sign-in screen says why")
        XCTAssertTrue(harness.app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertEqual(harness.log.count("DELETE"), 0)
        XCTAssertTrue(harness.app.handleAlarmPush(.received(registrationID: id)))
        XCTAssertFalse(harness.app.handleAlarmPush(.received(registrationID: AlarmFixture.registrationID)))
        XCTAssertFalse(harness.app.handleAlarmPush(.received(registrationID: nil)))
        harness.app.handleAlarmPush(.opened(registrationID: id))
        XCTAssertFalse(harness.app.pendingAlarmScreen)
    }

    func testSignOutAfterA401AndSameAccountLoginDeletesBeforeAnyReplacementUpload() async throws {
        let caps = AlarmFixture.capabilities(view: true)
        let harness = try await makeHarness(capabilities: caps)
        let app = harness.app
        let originalID = try await registerPushForRouting(harness)
        await harness.mock.setCapabilitiesError(.unauthorized)
        await app.refresh()
        XCTAssertTrue(app.sessionEnded)

        await harness.mock.setCapabilities(caps)
        await app.login(user: "owner", password: "fixture-password")
        XCTAssertEqual(app.phase, .ready)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: originalID)))
        let posts = await harness.api.registrations
        XCTAssertEqual(posts.count, 1)

        let signedOut = await app.signOut()
        XCTAssertTrue(signedOut)
        let deletes = await harness.api.deletedRegistrationIDs
        let liveRegistration = await harness.api.liveRegistration
        XCTAssertEqual(deletes, [nil])
        XCTAssertNil(liveRegistration)
    }

    func testOnlyASessionTheServerEndedIsExplained() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        XCTAssertFalse(harness.app.sessionEnded)
        _ = await harness.app.signOut()
        XCTAssertEqual(harness.app.phase, .needsAuth)
        XCTAssertFalse(harness.app.sessionEnded, "The user chose to sign out")
    }

    private func makeEnrolledPresence() throws -> (PresenceReporter, WritablePresenceStore, CountingPresenceLocation) {
        let store = WritablePresenceStore()
        store.isEnabled = true
        try store.saveHome(HomeLocation(latitude: 10.5, longitude: 20.25))
        let location = CountingPresenceLocation()
        return (PresenceReporter(api: nil, location: location, store: store), store, location)
    }

    func testARefusedSignOutOrAccountSwitchChangesNothingAndALaterSignOutEndsBoth() async throws {
        let (presence, store, _) = try makeEnrolledPresence()
        let tokens = MemoryDeviceTokenStore(nil)
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, presence: true),
                                            presence: presence, tokens: tokens)
        let app = harness.app
        try await enablePush(harness)
        XCTAssertNotNil(store.binding)
        // A token that can report presence, and a binding that cannot be removed: the session must not change.
        try tokens.save(StoredReceiptDeviceToken(
            server: AlarmFixture.origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: String(repeating: "q", count: 43), issuedPermissions: [Permission.presenceReport.rawValue],
            lastUsableCeiling: [], deviceScope: .device,
            credential: ReceiptDeviceToken(token: "alarm-device-token", tokenID: "alarm-token-id", expiresAt: .string("e"))
        ))
        store.failWrites = true

        let refused = await app.signOut()
        XCTAssertFalse(refused)
        await app.login(user: "second", password: "fake-password")
        XCTAssertEqual(app.sessionStorageError, .credentialStorage)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertTrue(app.presence.hasHome)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertEqual(harness.log.count("DELETE"), 0)
        var logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts, [])

        store.failWrites = false
        try tokens.clear()
        await harness.api.deleteGate.arm()
        let signOut = Task { await app.signOut() }
        try await waitUntil("delete in flight") { await harness.api.deleteGate.isWaiting }
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertFalse(app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 1)
        logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts, [], "The bearer is revoked only after the push delete")
        await harness.api.deleteGate.release()
        let signedOut = await signOut.value
        XCTAssertTrue(signedOut)
        logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts.map(\.token), [AlarmFixture.sessionToken])
    }

    func testAnExpiredSessionKeepsPushAndPresenceUntilAnotherAccountSignsIn() async throws {
        let (presence, _, _) = try makeEnrolledPresence()
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, presence: true), presence: presence)
        let app = harness.app
        try await enablePush(harness)
        await harness.mock.setCapabilitiesError(.unauthorized)
        await app.refresh()
        XCTAssertEqual(app.phase, .needsAuth)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertTrue(app.presence.isEnabled)
        XCTAssertTrue(app.presence.hasHome)
        XCTAssertEqual(harness.log.count("unregister"), 0)
        XCTAssertEqual(harness.log.count("DELETE"), 0)

        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true, presence: true, user: "second"))
        await app.login(user: "second", password: "fake-password")
        XCTAssertEqual(app.phase, .ready)
        XCTAssertFalse(app.alarmPush.isEnabled)
        XCTAssertFalse(app.presence.isEnabled)
        XCTAssertFalse(app.presence.hasHome)
        XCTAssertEqual(harness.log.count("unregister"), 1)
    }

    func testForegroundSamplesPresenceAndRefreshesPush() async throws {
        let (presence, _, location) = try makeEnrolledPresence()
        let features = ServerFeatures(
            authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil,
            isLegacy: false, supportsAlarmMemberAccess: true
        )
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, presence: true),
                                            features: features, presence: presence)
        try await enablePush(harness)
        let samples = location.stateRequests
        let registrations = harness.log.count("register")
        harness.app.enterForeground()
        try await waitUntil("both ran") {
            location.stateRequests > samples && harness.log.count("register") > registrations
        }
        harness.app.enterBackground()
    }

    private static let pairedToken = StoredReceiptDeviceToken(
        server: AlarmFixture.origin, provenance: .legacyCodeRedeem, actor: "owner", owner: "owner",
        ownerKey: String(repeating: "q", count: 43), issuedPermissions: [], lastUsableCeiling: [], deviceScope: .device,
        credential: ReceiptDeviceToken(token: "alarm-device-token", tokenID: "alarm-token-id", expiresAt: .string("e"))
    )

    func testUnpairAfterSameOriginReauthenticationAndFailedReplacementDeletesBothIDs() async throws {
        let caps = AlarmFixture.capabilities(view: true)
        let tokens = MemoryDeviceTokenStore(nil)
        let harness = try await makeHarness(capabilities: caps, tokens: tokens)
        let app = harness.app
        let originalID = try await registerPushForRouting(harness)
        await harness.mock.setCapabilities(Capabilities())
        XCTAssertTrue(app.saveAndConnect(AlarmFixture.origin.absoluteString))
        try await waitUntil("anonymous capabilities after resetting credentials") { app.phase == .ready }
        XCTAssertFalse(app.canViewAlarm)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: originalID)))

        await harness.mock.setCapabilities(caps)
        await app.login(user: "owner", password: "fixture-password")
        XCTAssertEqual(app.phase, .ready)
        XCTAssertTrue(app.alarmPush.isEnabled)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: originalID)))
        await harness.api.setRegisterError(.transient)
        app.handleAlarmPush(.registered(AlarmFixture.apnsToken))
        try await waitUntil("replacement upload failed") { app.alarmPush.notice == .failed }
        let posts = await harness.api.registrations
        let pending = try XCTUnwrap(posts.last?.0.registrationID)
        XCTAssertNotEqual(pending, originalID)
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: originalID)))
        XCTAssertTrue(app.handleAlarmPush(.received(registrationID: pending)))

        try tokens.save(Self.pairedToken)
        let target = try XCTUnwrap(app.receiptUnpairTarget())
        try await app.unpairReceipts(target)
        await app.alarmPush.joinPendingWrites()?.value
        let deletes = await harness.api.deletedRegistrationIDs
        let liveRegistration = await harness.api.liveRegistration
        XCTAssertEqual(deletes, [pending, nil])
        XCTAssertNil(liveRegistration)
        XCTAssertFalse(app.handleAlarmPush(.received(registrationID: originalID)))
    }

    func testUnpairDeletesTheRegistrationWithTheSession() async throws {
        let token = Self.pairedToken
        let tokens = MemoryDeviceTokenStore(nil)
        let revocation = HeldRevocationAPI()
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true), tokens: tokens,
                                            pairingAPI: revocation)
        try await enablePush(harness)
        try tokens.save(token)
        let target = AppState.ReceiptUnpairTarget(accessGeneration: harness.app.receiptAccessGeneration, token: token)
        tokens.failNextPendingSave()
        do {
            try await harness.app.unpairReceipts(target)
            XCTFail("The unpair could not be stored")
        } catch {}
        XCTAssertEqual(tokens.load(), token)
        XCTAssertTrue(harness.app.alarmPush.isEnabled, "A failed unpair keeps the alerts")
        XCTAssertEqual(harness.log.count("unregister"), 0)

        await revocation.gate.arm()
        let unpair = Task { try await harness.app.unpairReceipts(target) }
        try await waitUntil("the revocation in flight") { await revocation.gate.isWaiting }
        XCTAssertNil(tokens.load())
        XCTAssertFalse(harness.app.alarmPush.isEnabled, "The alerts end before hestia answers")
        await revocation.gate.release()
        try await unpair.value
        try await waitUntil("deleted") { await harness.api.unregistrations.count == 1 }
        XCTAssertFalse(harness.app.alarmPush.isEnabled)
        XCTAssertEqual(harness.log.count("unregister"), 1)
    }

    func testLosingAlarmViewStopsPushLocallyAndClosesTheScreen() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true))
        try await enablePush(harness)
        let store = try XCTUnwrap(harness.app.makeAlarmStore())
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: false))
        harness.app.enterForeground()
        try await waitUntil("grant removed") { !harness.app.canViewAlarm }
        XCTAssertTrue(store.isCleared)
        XCTAssertFalse(harness.app.alarmPush.isEnabled)
        let deletes = await harness.api.unregistrations
        XCTAssertEqual(deletes.count, 0, "Without alarm.view hestia would refuse the delete")
        harness.app.enterBackground()
    }

    func testAnOpenStreamRestartsWhenAlarmViewIsGranted() async throws {
        let contracts = Locked<[String?]>([])
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: false, ioc: true),
            events: { snapshot in
                contracts.withLock { $0.append(snapshot.contractVersion) }
                return AsyncStream { $0.yield(.connected) }
            },
            discovery: true
        )
        let app = harness.app
        try await waitUntil("stream open") { contracts.withLock { $0 } == [nil] }
        await app.refresh()
        XCTAssertEqual(contracts.withLock { $0 }, [nil], "Same contract: the stream stays")
        await harness.mock.setCapabilities(AlarmFixture.capabilities(view: true, ioc: true))
        await app.refresh()
        try await waitUntil("reopened") { contracts.withLock { $0 } == [nil, AlarmContract.liveEventVersion] }
        app.enterBackground()
    }

    func testTheLiveAlarmFrameRefreshesTheOpenScreenAndIsNegotiated() async throws {
        let snapshots = Locked<[SSESessionSnapshot]>([])
        let continuation = Locked<AsyncStream<EventStream.Event>.Continuation?>(nil)
        let harness = try await makeHarness(
            capabilities: AlarmFixture.capabilities(view: true, ioc: true, manager: false),
            events: { snapshot in
                snapshots.withLock { $0.append(snapshot) }
                let (stream, cont) = AsyncStream.makeStream(of: EventStream.Event.self)
                continuation.withLock { $0 = cont }
                return stream
            },
            discovery: true
        )
        let app = harness.app
        try await waitUntil("stream open") { continuation.withLock { $0 != nil } }
        XCTAssertEqual(snapshots.withLock { $0.first?.contractVersion }, AlarmContract.liveEventVersion)
        let store = try XCTUnwrap(app.makeAlarmStore())
        await store.load()
        let loads = await harness.api.statusLoads
        _ = continuation.withLock { $0?.yield(.alarm) }
        try await waitUntil("refreshed by the alarm frame") { await harness.api.statusLoads > loads }
        app.enterBackground()
    }

    func testVerifyAlarmAccessUnauthorizedEndsSessionOnce() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app
        await harness.mock.setAlarmAccessResult(.failure(APIError.unauthorized))
        let capBefore = await harness.mock.capabilityRequests.count
        let probeBefore = await harness.mock.probeOrigins.count

        await app.verifyAlarmAccess()
        await app.verifyAlarmAccess()

        XCTAssertEqual(app.phase, .needsAuth)
        let probes = await harness.mock.alarmAccessProbeCount
        let capAfter = await harness.mock.capabilityRequests.count
        let probeAfter = await harness.mock.probeOrigins.count
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(capAfter, capBefore)
        XCTAssertEqual(probeAfter, probeBefore)
    }

    func testVerifyAlarmAccessUnauthorizedAfterSignOutOrNewLoginChangesNothing() async throws {
        // Subcase 1: signed out before the 401 arrives.
        let harness1 = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app1 = harness1.app
        await harness1.mock.setAlarmAccessResult(.failure(APIError.unauthorized))
        await harness1.mock.setHoldAlarmAccess()
        let check1 = Task { await app1.verifyAlarmAccess() }
        try await waitUntil("quiet check held 1") { await harness1.mock.isAlarmAccessHeld }
        await app1.signOut()
        await harness1.mock.releaseAlarmAccess()
        await check1.value
        XCTAssertEqual(app1.phase, .needsAuth)
        XCTAssertNil(app1.notice)

        // Subcase 2: a newer sign-in is active before the old 401 arrives.
        let harness2 = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app2 = harness2.app
        await harness2.mock.setAlarmAccessResult(.failure(APIError.unauthorized))
        await harness2.mock.setHoldAlarmAccess()
        let check2 = Task { await app2.verifyAlarmAccess() }
        try await waitUntil("quiet check held 2") { await harness2.mock.isAlarmAccessHeld }
        await app2.login(user: "owner", password: "fake-password")
        XCTAssertEqual(app2.phase, .ready)
        await harness2.mock.releaseAlarmAccess()
        await check2.value
        XCTAssertEqual(app2.phase, .ready)
        XCTAssertTrue(app2.canViewAlarm)
    }

    func testVerifyAlarmAccessIgnores403And500AndOdd200Replies() async throws {
        let ignored: [Result<AlarmAccessCheck?, any Error>] = [
            .failure(APIError.forbidden),
            .failure(APIError.http(500)),
            .failure(URLError(.timedOut)),
            .success(nil),
            .success(AlarmAccessCheck(capabilities: Capabilities(user: nil, installation: [], isAuthOff: true),
                                      supportsAlarmMemberAccess: nil)),
            .success(AlarmAccessCheck(capabilities: Capabilities(user: "", installation: []),
                                      supportsAlarmMemberAccess: nil)),
            .success(AlarmAccessCheck(capabilities: Capabilities(user: "other-user", installation: []),
                                      supportsAlarmMemberAccess: nil)),
        ]
        for reply in ignored {
            let caps = Capabilities(
                user: "owner",
                installation: [.alarmView, .alarmControl, .iocView],
                ownBudget: .init(permissions: [.budgetView, .budgetReceiptsAdd], canView: true,
                                 canUseReceipts: true, canManageDevices: false)
            )
            let harness = try await makeHarness(capabilities: caps, discovery: true)
            let app = harness.app
            let store = try XCTUnwrap(app.makeAlarmStore())
            let capBefore = await harness.mock.capabilityRequests.count
            let probeBefore = await harness.mock.probeOrigins.count
            await harness.mock.setAlarmAccessResult(reply)

            await app.verifyAlarmAccess()

            XCTAssertEqual(app.phase, .ready)
            XCTAssertTrue(app.canViewAlarm)
            XCTAssertTrue(app.canControlAlarm)
            XCTAssertFalse(store.isCleared)
            XCTAssertNil(app.notice)
            let capAfter = await harness.mock.capabilityRequests.count
            let probeAfter = await harness.mock.probeOrigins.count
            XCTAssertEqual(capAfter, capBefore)
            XCTAssertEqual(probeAfter, probeBefore)
        }
    }

    func testVerifyAlarmAccessUpdatesOnlyAlarmPermissionsWhenSettled() async throws {
        let initial = Capabilities(
            user: "owner",
            installation: [.alarmView, .alarmControl, .iocView],
            ownBudget: .init(permissions: [.budgetView, .budgetReceiptsAdd], canView: true,
                             canUseReceipts: true, canManageDevices: false)
        )
        let harness = try await makeHarness(capabilities: initial, discovery: true)
        let app = harness.app
        let store = try XCTUnwrap(app.makeAlarmStore())
        // Server reply omits iocView and budget and withdraws alarmView.
        let narrowed = Capabilities(user: "owner", installation: [])
        await harness.mock.setAlarmAccessResult(
            .success(AlarmAccessCheck(capabilities: narrowed, supportsAlarmMemberAccess: nil))
        )

        await app.verifyAlarmAccess()

        XCTAssertFalse(app.canViewAlarm)
        XCTAssertFalse(app.canControlAlarm)
        XCTAssertTrue(store.isCleared)
        XCTAssertEqual(app.notice, .forbidden)
        XCTAssertEqual(app.capabilities?.installation, [.iocView], "Non-alarm permissions stay untouched")
        XCTAssertEqual(app.capabilities?.ownBudget, initial.ownBudget, "Budget grants stay untouched")
        XCTAssertEqual(app.serverFeatures?.supportsAlarmMemberAccess, true,
                       "Unreadable version flags do not downgrade a known server")
    }

    func testVerifyAlarmAccessSkipsWhenAnotherCheckRunsOrInBackground() async throws {
        let harness = try await makeHarness(capabilities: AlarmFixture.capabilities(view: true, control: true))
        let app = harness.app

        // Background: no check.
        app.enterBackground()
        await app.verifyAlarmAccess()
        let afterBackground = await harness.mock.alarmAccessProbeCount
        XCTAssertEqual(afterBackground, 0)

        // Full capability refresh in flight: no quiet check.
        await harness.mock.setHoldCapabilities()
        app.enterForeground()
        try await waitUntil("foreground refresh held") { await harness.mock.isCapabilitiesHeld }
        await app.verifyAlarmAccess()
        let duringRefresh = await harness.mock.alarmAccessProbeCount
        XCTAssertEqual(duringRefresh, 0)
        await harness.mock.releaseCapabilities()
        try await waitUntil("foreground refresh settled") { await !harness.mock.isCapabilitiesHeld }

        // Quiet check already running: second overlapping check is skipped.
        await harness.mock.setHoldAlarmAccess()
        let first = Task { await app.verifyAlarmAccess() }
        try await waitUntil("first quiet check held") { await harness.mock.isAlarmAccessHeld }
        await app.verifyAlarmAccess()
        let duringQuiet = await harness.mock.alarmAccessProbeCount
        XCTAssertEqual(duringQuiet, 1)
        await harness.mock.releaseAlarmAccess()
        await first.value
        app.enterBackground()
    }

    func testVerifyAlarmAccessDoesNotSkipForegroundPresenceOrPushRefresh() async throws {
        let features = ServerFeatures(
            authContract: 2,
            features: [.capabilities, .deviceExchange],
            qrOrigin: nil,
            isLegacy: false,
            supportsAlarmMemberAccess: true
        )
        let caps = Capabilities(
            user: "owner",
            installation: [.alarmView, .alarmControl, .presenceReport],
            ownBudget: .init(permissions: [.budgetReceiptsAdd], canView: false,
                             canUseReceipts: true, canManageDevices: false)
        )
        let capsWithoutReceipts = Capabilities(
            user: "owner",
            installation: [.alarmView, .alarmControl, .presenceReport]
        )
        let existingToken = StoredReceiptDeviceToken(
            server: AlarmFixture.origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: "ok-1", issuedPermissions: [Permission.presenceReport.rawValue],
            lastUsableCeiling: [], deviceScope: .device,
            credential: ReceiptDeviceToken(token: "hdt1.existing", tokenID: "tid-0", expiresAt: .string("e"))
        )
        let pairingAPI = HeldAlarmPairingAPI()
        let location = CountingPresenceLocation()
        let homeStore = WritablePresenceStore()
        homeStore.isEnabled = true
        try homeStore.saveHome(HomeLocation(latitude: 53.3498, longitude: -6.2603))
        let tokens = MemoryDeviceTokenStore(existingToken)
        let presence = PresenceReporter(api: nil, location: location, store: homeStore)
        let harness = try await makeHarness(
            capabilities: capsWithoutReceipts, features: features, presence: presence,
            tokens: tokens, pairingAPI: pairingAPI
        )
        let app = harness.app
        try await enablePush(harness)
        await harness.mock.setCapabilities(caps)

        await pairingAPI.hold(throwing: DeviceExchangeError.http(status: 409, code: "device_token_limit_reached"))
        app.enterForeground()
        try await waitUntil("foreground exchange held") { await pairingAPI.isHeld }
        let statesWhileHeld = location.stateRequests
        let regsWhileHeld = harness.log.count("register")
        // Run a quiet alarm check while finishForegroundRefresh awaits exchangeDeviceToken.
        await harness.mock.setAlarmAccessResult(
            .success(AlarmAccessCheck(
                capabilities: Capabilities(user: "owner", installation: [.alarmView, .presenceReport]),
                supportsAlarmMemberAccess: true
            ))
        )
        await app.verifyAlarmAccess()
        XCTAssertFalse(app.canControlAlarm)
        await pairingAPI.release()

        try await waitUntil("presence refreshed") { location.stateRequests > statesWhileHeld }
        try await waitUntil("push refreshed") {
            harness.log.count("register") > regsWhileHeld
        }
        app.enterBackground()
    }

    func testAPIClientProbeAlarmAccessUsesSingleProbeAndSettlesOnlyValidReplies() async throws {
        let transport = AlarmTransport()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.alarm.probe.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: AlarmFixture.origin, actor: "owner", token: AlarmFixture.sessionToken)
        let client = APIClient(transport: transport, sessionStore: session)

        let featuresOK = """
        {"auth_contract":2,"features":["capabilities"],"qr_origin":null,
         "receipt_device_transaction_search":true,"receipt_device_evidence":true,
         "receipt_device_group_detail":true,"budget_delegated_read":true,"budget_native_edit":true}
        """
        let capsOK = """
        {"user":"owner","actor_tag":"owner","installation_permissions":["alarm.view","alarm.control"],
         "own_budget":null,"delegated_receipts":null,"household_available":false}
        """
        transport.routeResponse = { record in
            if record.path == "/api/auth/features" { return (200, featuresOK) }
            if record.path == "/api/me/capabilities" { return (200, capsOK) }
            return nil
        }
        let settled = try await client.probeAlarmAccess(on: AlarmFixture.origin)
        XCTAssertEqual(settled?.capabilities.installation, [.alarmView, .alarmControl])
        XCTAssertEqual(settled?.supportsAlarmMemberAccess, true)
        XCTAssertEqual(transport.records.count, 2)
        XCTAssertEqual(transport.records.map(\.path), ["/api/auth/features", "/api/me/capabilities"])

        // 403 on features returns nil without calling /api/me/capabilities.
        transport.routeResponse = { record in
            record.path == "/api/auth/features" ? (403, #"{"detail":"denied"}"#) : nil
        }
        let countBefore403 = transport.records.count
        let deniedFeatures = try await client.probeAlarmAccess(on: AlarmFixture.origin)
        XCTAssertNil(deniedFeatures)
        XCTAssertEqual(transport.records.count, countBefore403 + 1)

        // Odd 200 on features or capabilities throws rather than settling.
        transport.routeResponse = { record in
            record.path == "/api/auth/features" ? (200, "<html>proxy</html>") : nil
        }
        do {
            _ = try await client.probeAlarmAccess(on: AlarmFixture.origin)
            XCTFail("Expected odd features 200 to throw")
        } catch {}

        transport.routeResponse = { record in
            if record.path == "/api/auth/features" { return (200, featuresOK) }
            if record.path == "/api/me/capabilities" { return (200, "{}") }
            return nil
        }
        do {
            _ = try await client.probeAlarmAccess(on: AlarmFixture.origin)
            XCTFail("Expected odd capabilities 200 to throw")
        } catch {}

        // 401 on capabilities throws .unauthorized; 403 and 500 throw non-unauthorized errors.
        for (code, expected) in [(401, APIError.unauthorized), (403, APIError.forbidden), (500, APIError.http(500))] {
            transport.routeResponse = { record in
                if record.path == "/api/auth/features" { return (200, featuresOK) }
                if record.path == "/api/me/capabilities" { return (code, #"{"detail":"err"}"#) }
                return nil
            }
            do {
                _ = try await client.probeAlarmAccess(on: AlarmFixture.origin)
                XCTFail("Expected HTTP \(code) to throw")
            } catch {
                XCTAssertEqual(APIError.wrap(error), expected)
            }
        }
    }
}

private actor HeldAlarmPairingAPI: DevicePairingAPI {
    private var holdNext = false
    private var nextError: (any Error)?
    private var gate: CheckedContinuation<Void, Never>?
    var isHeld: Bool { gate != nil }
    func hold(throwing error: (any Error)? = nil) {
        holdNext = true
        nextError = error
    }
    func release() {
        holdNext = false
        gate?.resume()
        gate = nil
    }
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        if let error = nextError {
            nextError = nil
            throw error
        }
        return ExchangedDeviceToken(
            credential: ReceiptDeviceToken(token: "hdt1.new", tokenID: "tid-1", expiresAt: .string("e")),
            scope: .device, actor: session.actor ?? "owner", owner: session.actor ?? "owner", ownerKey: "ok-1",
            issuedPermissions: [Permission.budgetReceiptsAdd.rawValue, Permission.presenceReport.rawValue]
        )
    }
    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {}
}
