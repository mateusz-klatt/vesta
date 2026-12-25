import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
@testable import Vesta

/// hestia's alarm screen and presence devices, with holds for the interleavings. Synthetic data only.
actor AlarmDevicesAPIStub: AlarmAPI, AlarmDevicesAPI {
    static let origin = URL(string: "https://hestia.example")!
    static let target = AlarmSessionTarget(origin: origin, token: "v2.devices.session")

    static func device(_ id: String, state: PresenceState? = .home, platform: AlarmDevicePlatform? = .ios,
                       silent: Bool = false) -> AlarmDeviceWire {
        AlarmDeviceWire(deviceId: id, username: "test-user", deviceName: "Synthetic \(id)", platform: platform,
                        state: state, lastSeenAt: state == nil ? nil : 1_800_000_000, silent: silent)
    }

    private(set) var calls: [String] = []
    private(set) var targets: [AlarmSessionTarget] = []
    private(set) var statusLoads = 0
    private var statusError: AlarmAPIError?
    private var modeError = AlarmAPIError.transient
    private var listResult: Result<[AlarmDeviceWire], AlarmAPIError> = .success([])
    private var unenrollResult: Result<Bool, AlarmAPIError> = .success(false)
    private var statusArmed = false
    private var holdsList = false
    private var holdsUnenroll = false
    private var listWaiter: CheckedContinuation<Void, Never>?
    private var unenrollWaiter: CheckedContinuation<Void, Never>?

    var isListWaiting: Bool { listWaiter != nil }
    var isUnenrollWaiting: Bool { unenrollWaiter != nil }

    func count(_ call: String) -> Int { calls.filter { $0 == call }.count }
    func setList(_ result: Result<[AlarmDeviceWire], AlarmAPIError>) { listResult = result }
    /// The answer to the next removals: `effective_armed`, or a failure.
    func setUnenroll(_ result: Result<Bool, AlarmAPIError>) { unenrollResult = result }
    func setStatusError(_ error: AlarmAPIError?) { statusError = error }
    func setModeError(_ error: AlarmAPIError) { modeError = error }
    func holdList() { holdsList = true }
    func holdUnenroll() { holdsUnenroll = true }

    func releaseList() {
        listWaiter?.resume()
        listWaiter = nil
    }

    func releaseUnenroll() {
        unenrollWaiter?.resume()
        unenrollWaiter = nil
    }

    func alarmDevices(at target: AlarmSessionTarget) async throws -> [AlarmDeviceWire] {
        calls.append("GET devices")
        targets.append(target)
        // A held read answers with the list from before the hold, like a response already on its way.
        let result = listResult
        if holdsList {
            holdsList = false
            await withCheckedContinuation { listWaiter = $0 }
        }
        return try result.get()
    }

    func unenrollAlarmDevice(id: String, at target: AlarmSessionTarget) async throws -> AlarmDeviceUnenrollResultWire {
        calls.append("POST unenroll \(id)")
        targets.append(target)
        if holdsUnenroll {
            holdsUnenroll = false
            await withCheckedContinuation { unenrollWaiter = $0 }
        }
        let armed = try unenrollResult.get()
        if case .success(let devices) = listResult {
            listResult = .success(devices.filter { $0.deviceId != id })
        }
        statusArmed = armed
        return AlarmDeviceUnenrollResultWire(effectiveArmed: armed)
    }

    func alarmStatus(at target: AlarmSessionTarget) async throws -> AlarmStatusWire {
        statusLoads += 1
        if let statusError { throw statusError }
        return AlarmStatusWire(mode: .auto, modeSetBy: "test-user", modeSetAt: 1_800_000_000, effectiveArmed: statusArmed,
                               household: statusArmed ? .empty : .occupied, members: [], lastEvent: nil)
    }

    func alarmEvents(cursor: String?, limit: Int, at target: AlarmSessionTarget) async throws -> AlarmEventsPageWire {
        AlarmEventsPageWire(events: [], nextCursor: nil)
    }

    func setAlarmMode(_ mode: AlarmSettableMode, at target: AlarmSessionTarget) async throws -> AlarmModeResultWire {
        throw modeError
    }

    func acknowledgeAlarmEvent(id: String, at target: AlarmSessionTarget) async throws -> AlarmEventRecordWire {
        throw AlarmAPIError.transient
    }
}

// MARK: - Store

@MainActor
final class AlarmDevicesStoreTests: XCTestCase {
    private var api: AlarmDevicesAPIStub!
    private var manage = true
    private var current = true
    private var forbidden = 0
    private var unauthorized = 0
    private var removed: [String] = []

    private let phone = AlarmDevicesAPIStub.device("test-phone")
    private let tablet = AlarmDevicesAPIStub.device("test-tablet", state: nil, platform: nil)

    override func setUp() async throws {
        api = AlarmDevicesAPIStub()
        manage = true
        current = true
        forbidden = 0
        unauthorized = 0
        removed = []
    }

    private func makeStore() -> AlarmDevicesStore {
        AlarmDevicesStore(api: api, target: AlarmDevicesAPIStub.target,
                          canManage: { [unowned self] in manage }, isCurrent: { [unowned self] in current },
                          onForbidden: { [unowned self] in forbidden += 1 },
                          onUnauthorized: { [unowned self] in unauthorized += 1 },
                          onRemoved: { [unowned self] in removed.append($0) })
    }

    private func ids(_ store: AlarmDevicesStore) -> [String]? { store.devices?.map(\.deviceId) }

    func testLoadShowsTheDevicesAnEmptyListAndTheLoadingState() async throws {
        let store = makeStore()
        XCTAssertNil(store.devices, "Nothing is listed before the first answer")
        await api.holdList()
        let loading = Task { await store.load() }
        try await waitUntil("in flight") { await self.api.isListWaiting }
        XCTAssertTrue(store.isLoading)
        XCTAssertNil(store.devices)
        await api.releaseList()
        await loading.value
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.devices, [], "An empty list is an answer, not a failure")
        XCTAssertNil(store.failure)

        await api.setList(.success([phone, tablet]))
        await store.load()
        XCTAssertEqual(store.devices, [phone, tablet])
        let targets = await api.targets
        XCTAssertEqual(targets, [AlarmDevicesAPIStub.target, AlarmDevicesAPIStub.target])
    }

    func testLoadFailuresMapToNoticesAndCallbacks() async throws {
        await api.setList(.success([phone]))
        let store = makeStore()
        await store.load()
        let failures: [(AlarmAPIError, AlarmDevicesStore.Failure)] = [
            (.transient, .load), (.rejected, .load), (.unavailable, .unsupported),
            (.rateLimited(retryAfter: 3), .rateLimited),
        ]
        for (error, expected) in failures {
            await api.setList(.failure(error))
            await store.load()
            XCTAssertEqual(store.failure, expected, "\(error)")
            XCTAssertEqual(store.devices, [phone], "A failed read keeps the list")
        }
        XCTAssertEqual(unauthorized, 0)
        await api.setList(.failure(.unauthorized))
        await store.load()
        XCTAssertEqual(unauthorized, 1)
        await api.setList(.failure(.forbidden))
        await store.load()
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertEqual(forbidden, 1)
        XCTAssertNil(store.devices, "A refusal hides the rows")
        XCTAssertFalse(store.canManage)
        await api.setList(.success([phone]))
        await store.load()
        XCTAssertNil(store.failure)
        XCTAssertTrue(store.canManage)
        XCTAssertFalse(store.isLoading)
    }

    func testInitialLoadFailureOffersRetryOnlyWhenRetryCanHelp() async {
        let store = makeStore()
        XCTAssertFalse(store.canRetryInitialLoad)

        await api.setList(.failure(.transient))
        await store.load()
        XCTAssertNil(store.devices)
        XCTAssertEqual(store.failure, .load)
        XCTAssertTrue(store.canRetryInitialLoad)

        await api.setList(.failure(.unavailable))
        await store.load()
        XCTAssertEqual(store.failure, .unsupported)
        XCTAssertFalse(store.canRetryInitialLoad)

        await api.setList(.failure(.forbidden))
        await store.load()
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertFalse(store.canRetryInitialLoad)

        await api.setList(.success([phone]))
        await store.load()
        XCTAssertEqual(store.devices, [phone])
        XCTAssertFalse(store.canRetryInitialLoad)
    }

    func testARefusedRemovalHidesTheRowsAndAnEarlierReadCannotBringThemBack() async throws {
        await api.setList(.success([phone]))
        let store = makeStore()
        await store.load()
        await api.holdList()
        let read = Task { await store.load() }
        try await waitUntil("read in flight") { await self.api.isListWaiting }
        await api.setUnenroll(.failure(.forbidden))
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(forbidden, 1)
        XCTAssertFalse(store.isLoading)
        await api.releaseList()
        await read.value
        XCTAssertNil(store.devices)
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertNil(store.confirmRemoval(phone))
        store.requestRemoval(phone)
        XCTAssertNil(store.pendingRemoval)
    }

    func testAnOlderReadsRefusalHidesTheRowsAndOnlyALaterReadRestoresThem() async throws {
        await api.setList(.failure(.forbidden))
        let store = makeStore()
        await api.holdList()
        let older = Task { await store.reload() }
        try await waitUntil("older read in flight") { await self.api.isListWaiting }
        await api.setList(.success([phone]))
        await store.reload()
        XCTAssertEqual(store.devices, [phone])
        await api.releaseList()
        await older.value
        XCTAssertNil(store.devices)
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertFalse(store.canManage)
        XCTAssertEqual(forbidden, 1)
        await store.reload()
        XCTAssertEqual(store.devices, [phone])
        XCTAssertTrue(store.canManage)

        await api.setList(.failure(.transient))
        await api.holdList()
        let failing = Task { await store.reload() }
        try await waitUntil("failing read in flight") { await self.api.isListWaiting }
        await api.setList(.success([phone]))
        await store.reload()
        await api.releaseList()
        await failing.value
        XCTAssertNil(store.failure, "Any other failure of an older read is dropped")
    }

    func testAccessLostDuringAReadDiscardsTheList() async throws {
        await api.setList(.success([phone]))
        let store = makeStore()
        await store.load()
        await api.holdList()
        let read = Task { await store.load() }
        try await waitUntil("read in flight") { await self.api.isListWaiting }
        store.requestRemoval(phone)
        XCTAssertTrue(store.isConfirmingRemoval)
        manage = false
        XCTAssertFalse(store.isConfirmingRemoval, "The dialog goes away with the grant")
        await api.releaseList()
        await read.value
        XCTAssertNil(store.devices)
        XCTAssertEqual(store.failure, .forbidden)
        XCTAssertFalse(store.isLoading)
    }

    func testClosingTheScreenDropsItsNoticesButNotARemovalInFlight() async throws {
        await api.setList(.success([phone, tablet]))
        let store = makeStore()
        await store.reload()
        store.requestRemoval(phone)
        await api.setUnenroll(.success(true))
        await api.holdUnenroll()
        let removal = try XCTUnwrap(store.confirmRemoval(phone))
        try await waitUntil("in flight") { await self.api.isUnenrollWaiting }
        store.screenClosed()
        await store.reload()
        XCTAssertEqual(store.removing, "test-phone")
        XCTAssertNil(store.confirmRemoval(tablet))
        await api.releaseUnenroll()
        await removal.value
        XCTAssertEqual(ids(store), ["test-tablet"])
        await store.reload()
        XCTAssertTrue(store.armedByRemoval, "Opening the screen still announces it")
        store.screenClosed()
        XCTAssertFalse(store.armedByRemoval)

        await api.setUnenroll(.failure(.transient))
        await store.confirmRemoval(tablet)?.value
        store.requestRemoval(tablet)
        store.screenClosed()
        XCTAssertNil(store.failure)
        XCTAssertNil(store.pendingRemoval)
    }

    func testAnOlderServerSaysItIsNotSupportedYet() async throws {
        await api.setList(.failure(.unavailable))
        let store = makeStore()
        await store.load()
        XCTAssertNil(store.devices)
        XCTAssertEqual(store.failure, .unsupported)
        XCTAssertEqual(store.failure?.message.key, "Your server doesn’t support this yet.")
    }

    func testRemovalAsksFirstAndADoubleTapSendsOnce() async throws {
        await api.setList(.success([phone, tablet]))
        let store = makeStore()
        await store.load()
        store.requestRemoval(phone)
        XCTAssertEqual(store.pendingRemoval, phone)
        store.cancelRemoval()
        XCTAssertNil(store.pendingRemoval)
        var posts = await api.calls.filter { $0.hasPrefix("POST") }
        XCTAssertEqual(posts, [], "Nothing is sent before the confirmation")

        store.requestRemoval(phone)
        await api.holdUnenroll()
        let first = try XCTUnwrap(store.confirmRemoval(phone))
        XCTAssertNil(store.pendingRemoval)
        XCTAssertEqual(store.removing, "test-phone")
        try await waitUntil("in flight") { await self.api.isUnenrollWaiting }
        XCTAssertNil(store.confirmRemoval(phone), "A second tap sends nothing")
        XCTAssertNil(store.confirmRemoval(tablet), "One removal at a time")
        store.requestRemoval(tablet)
        XCTAssertNil(store.pendingRemoval)
        await api.releaseUnenroll()
        await first.value
        posts = await api.calls.filter { $0.hasPrefix("POST") }
        XCTAssertEqual(posts, ["POST unenroll test-phone"])
        XCTAssertNil(store.removing)
        XCTAssertEqual(ids(store), ["test-tablet"])
        XCTAssertEqual(removed, ["test-phone"])
    }

    func testAfterARemovalTheListReloadsAndAnArmedAlarmIsSaid() async throws {
        await api.setList(.success([phone, tablet]))
        await api.setUnenroll(.success(true))
        let store = makeStore()
        await store.load()
        XCTAssertFalse(store.armedByRemoval)
        await store.confirmRemoval(phone)?.value
        XCTAssertTrue(store.armedByRemoval, "hestia answered with the alarm armed")
        XCTAssertNil(store.failure)
        let calls = await api.calls
        XCTAssertEqual(calls, ["GET devices", "POST unenroll test-phone", "GET devices"])
        XCTAssertEqual(ids(store), ["test-tablet"])
        XCTAssertEqual(removed, ["test-phone"])

        await api.setUnenroll(.success(false))
        await store.confirmRemoval(tablet)?.value
        XCTAssertFalse(store.armedByRemoval)
        XCTAssertEqual(store.devices, [])

        await api.setList(.success([phone]))
        await api.setUnenroll(.success(true))
        await store.load()
        await store.confirmRemoval(phone)?.value
        XCTAssertTrue(store.armedByRemoval)
        await store.load()
        XCTAssertFalse(store.armedByRemoval, "A pull to refresh starts over")
    }

    func testARemovedDeviceStaysGoneWhenTheReloadFails() async throws {
        await api.setList(.success([phone, tablet]))
        let store = makeStore()
        await store.load()
        await api.setList(.failure(.transient))
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(store.failure, .load)
        XCTAssertEqual(ids(store), ["test-tablet"])
    }

    func testADeviceThatIsAlreadyGoneReloadsWithoutAFailure() async throws {
        await api.setList(.success([phone, tablet]))
        let store = makeStore()
        await store.load()
        await api.setList(.success([tablet]))
        await api.setUnenroll(.failure(.notFound))
        await store.confirmRemoval(phone)?.value
        XCTAssertNil(store.failure)
        XCTAssertEqual(ids(store), ["test-tablet"])
        XCTAssertFalse(store.armedByRemoval)
        let reads = await api.count("GET devices")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(removed, ["test-phone"], "The alarm status is read again as well")
    }

    func testRemovalFailuresKeepTheDeviceAndShowANotice() async throws {
        await api.setList(.success([phone]))
        let store = makeStore()
        await store.load()
        let failures: [(AlarmAPIError, AlarmDevicesStore.Failure)] = [
            (.transient, .remove), (.rejected, .remove), (.unavailable, .unsupported),
            (.rateLimited(retryAfter: 9), .rateLimited),
        ]
        for (error, expected) in failures {
            await api.setUnenroll(.failure(error))
            await store.confirmRemoval(phone)?.value
            XCTAssertEqual(store.failure, expected, "\(error)")
            XCTAssertNil(store.removing, "\(error)")
        }
        await api.setUnenroll(.failure(.unauthorized))
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(unauthorized, 1)
        XCTAssertEqual(ids(store), ["test-phone"])
        XCTAssertEqual(removed, [])
        let reads = await api.count("GET devices")
        XCTAssertEqual(reads, 1, "A failed removal changes nothing to read again")

        await api.setUnenroll(.failure(.transient))
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(store.failure, .remove)
        await store.load()
        XCTAssertNil(store.failure, "Opening or pulling again drops the old notice")

        await api.setUnenroll(.success(false))
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(store.devices, [], "The retry goes through")
        for failure in [AlarmDevicesStore.Failure.load, .remove, .unsupported, .forbidden, .rateLimited] {
            XCTAssertFalse(failure.message.key.isEmpty)
        }
    }

    func testAReadStartedBeforeARemovalCannotBringTheDeviceBack() async throws {
        await api.setList(.success([phone, tablet]))
        let store = makeStore()
        await store.load()
        await api.holdList()
        let stale = Task { await store.load() }
        try await waitUntil("stale read in flight") { await self.api.isListWaiting }
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(ids(store), ["test-tablet"])
        await api.releaseList()
        await stale.value
        XCTAssertEqual(ids(store), ["test-tablet"], "The older answer still lists the removed device")
        XCTAssertFalse(store.isLoading)
    }

    func testAFailedRemovalDuringAReadKeepsItsNotice() async throws {
        await api.setList(.success([phone]))
        let store = makeStore()
        await store.load()
        await api.holdList()
        let read = Task { await store.load() }
        try await waitUntil("read in flight") { await self.api.isListWaiting }
        await api.setUnenroll(.failure(.transient))
        await store.confirmRemoval(phone)?.value
        XCTAssertEqual(store.failure, .remove)
        await api.releaseList()
        await read.value
        XCTAssertEqual(store.failure, .remove, "The read that was already running does not hide it")
    }

    func testClearAndAStaleSessionDiscardLateResults() async throws {
        await api.setList(.success([phone]))
        let store = makeStore()
        await store.load()
        await api.holdUnenroll()
        let pending = try XCTUnwrap(store.confirmRemoval(phone))
        try await waitUntil("in flight") { await self.api.isUnenrollWaiting }
        store.clear()
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.removing)
        XCTAssertNil(store.pendingRemoval)
        XCTAssertFalse(store.canManage)
        await api.releaseUnenroll()
        await pending.value
        XCTAssertEqual(removed, ["test-phone"], "The owner hears of it and checks the session")
        XCTAssertEqual(ids(store), ["test-phone"])
        await store.load()
        let reads = await api.count("GET devices")
        XCTAssertEqual(reads, 1, "A cleared store reads nothing")

        // The session changed while the removal was in flight: its answer is for the old one.
        await api.setList(.success([phone]))
        let changing = makeStore()
        await changing.load()
        await api.holdUnenroll()
        let late = try XCTUnwrap(changing.confirmRemoval(phone))
        try await waitUntil("in flight again") { await self.api.isUnenrollWaiting }
        current = false
        await api.releaseUnenroll()
        await late.value
        XCTAssertEqual(removed, ["test-phone", "test-phone"])
        XCTAssertNil(changing.removing)
        XCTAssertEqual(ids(changing), ["test-phone"])

        let stale = makeStore()
        await stale.load()
        XCTAssertNil(stale.devices)
        XCTAssertNil(stale.failure)
        let posts = await api.calls.filter { $0.hasPrefix("POST") }.count
        await stale.confirmRemoval(phone)?.value
        let postsAfter = await api.calls.filter { $0.hasPrefix("POST") }.count
        XCTAssertEqual(postsAfter, posts, "Nothing is sent for a session that is no longer current")
        XCTAssertNil(stale.removing)
    }

    func testWithoutControlNothingIsRemoved() async throws {
        await api.setList(.success([phone]))
        manage = false
        let store = makeStore()
        await store.load()
        XCTAssertNil(store.devices)
        XCTAssertFalse(store.canManage)
        store.requestRemoval(phone)
        XCTAssertNil(store.pendingRemoval)
        XCTAssertNil(store.confirmRemoval(phone))
        let posts = await api.calls.filter { $0.hasPrefix("POST") }
        XCTAssertEqual(posts, [])
    }

    func testClosingTheAlarmScreenLeavesTheDevicesToTheSession() async {
        let devices = makeStore()
        let alarm = AlarmStore(api: api, target: AlarmDevicesAPIStub.target, canControl: { true }, devices: devices)
        alarm.clear()
        XCTAssertFalse(devices.isCleared)
        XCTAssertNil(AlarmStore(api: api, target: AlarmDevicesAPIStub.target, canControl: { true }).devices,
                     "Without the devices client the screen offers no row")
    }
}

// MARK: - Wire and presentation

final class AlarmDevicesWireTests: XCTestCase {
    func testTheListDecodesLenientlyAndUnknownValuesDegrade() throws {
        let json = """
        {"devices":[
          {"device_id":"test-phone","username":"test-user","device_name":"Synthetic Phone","platform":"ios",
           "state":"away","last_seen_at":1800000000.0,"enrolled_at":1799000000.0,"silent":true,"future_key":{"a":1},
           "credential_ends_at":1815552000.0,"credential_ending":false},
          {"device_id":"test-tablet","username":"test-user","device_name":"Synthetic Tablet","platform":null,
           "state":null,"last_seen_at":null,"enrolled_at":1799000000.0,"silent":false},
          {"device_id":"test-watch","username":"other-user","device_name":"Synthetic Watch","platform":"watchos",
           "state":"asleep","last_seen_at":1800000100,"enrolled_at":1799000000.0,"silent":false},
          {"device_id":"test-droid","username":"other-user","device_name":"Synthetic Droid","platform":"android",
           "state":"home","last_seen_at":1800000200.5,"enrolled_at":1799000000.0,"silent":false,
           "credential_ends_at":1801000000,"credential_ending":true}
        ],"silent_device_threshold_s":604800,"future":true}
        """
        let devices = try JSONDecoder().decode(AlarmDevicesListWire.self, from: Data(json.utf8)).devices
        XCTAssertEqual(devices.map(\.id), ["test-phone", "test-tablet", "test-watch", "test-droid"])
        XCTAssertEqual(devices.map(\.platform), [.ios, nil, .unknown, .android])
        XCTAssertEqual(devices.map(\.state), [.away, nil, .unknown, .home])
        XCTAssertEqual(devices.map(\.silent), [true, false, false, false])
        XCTAssertEqual(devices[0].lastSeenDate, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(devices[1].lastSeenDate)
        // An older hestia doesn't say until when a pairing is valid.
        XCTAssertEqual(devices.map(\.pairingEndDate), [Date(timeIntervalSince1970: 1_815_552_000), nil, nil,
                                                        Date(timeIntervalSince1970: 1_801_000_000)])
        XCTAssertEqual(devices.map(\.needsNewPairing), [false, false, false, true])
        XCTAssertEqual(devices[0].deviceName, "Synthetic Phone")
        XCTAssertEqual(devices[2].username, "other-user")

        let first = try XCTUnwrap(devices.first)
        let polish = AlarmPresentation.removalMessage(first, locale: Locale(identifier: "pl"))
        XCTAssertTrue(polish.hasPrefix("\(first.deviceName)\n\nW trybie"), polish)
        XCTAssertEqual(devices.map { AlarmPresentation.deviceOwner($0) },
                       ["test-user · iOS", "test-user", "other-user", "other-user · Android"])
        XCTAssertEqual(devices.map { AlarmPresentation.deviceState($0.state).key },
                       ["Away", "Not reported yet", "Unknown", "At home"])
        XCTAssertNil(AlarmPresentation.platform(.unknown))
        XCTAssertNil(AlarmPresentation.platform(nil))

        let empty = try JSONDecoder().decode(AlarmDevicesListWire.self,
                                             from: Data(#"{"devices":[],"silent_device_threshold_s":86400}"#.utf8))
        XCTAssertEqual(empty.devices, [])
    }

    func testTheUnenrollBodyAndAnswer() throws {
        let body = try JSONEncoder().encode(AlarmDeviceUnenrollRequestWire(deviceId: "test-phone"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["device_id": "test-phone"])
        let answer = #"{"ok":true,"device_id":"test-phone","username":"test-user","effective_armed":true,"future":1}"#
        XCTAssertTrue(try JSONDecoder().decode(AlarmDeviceUnenrollResultWire.self, from: Data(answer.utf8)).effectiveArmed)
    }
}

// MARK: - Client

private final class DevicesTransport: ClientTransport, @unchecked Sendable {
    struct Record: Sendable {
        let method: HTTPRequest.Method
        let path: String?
        let authorization: String?
        let cookie: String?
        let contract: String?
        let contentType: String?
        let body: [String: String]
    }

    static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!

    private let lock = NSLock()
    private var recorded: [Record] = []
    var status = 200
    var json = #"{"devices":[]}"#
    var retryAfter: String?
    var error: URLError?
    /// The only contract that this hestia accepts, instead of any.
    var onlyContract: String?

    var records: [Record] { lock.withLock { recorded } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var decoded: [String: String] = [:]
        if let body {
            let data = try await Data(collecting: body, upTo: 4096)
            decoded = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        lock.withLock {
            recorded.append(Record(method: request.method, path: request.path,
                                   authorization: request.headerFields[.authorization],
                                   cookie: request.headerFields[.cookie],
                                   contract: request.headerFields[Self.contractHeader],
                                   contentType: request.headerFields[.contentType], body: decoded))
        }
        if let error { throw error }
        let isRefused = onlyContract != nil && request.headerFields[Self.contractHeader] != onlyContract
        var response = HTTPResponse(status: .init(code: isRefused ? 400 : status))
        response.headerFields[.contentType] = "application/json"
        if let retryAfter { response.headerFields[HTTPField.Name("Retry-After")!] = retryAfter }
        return (response, HTTPBody(isRefused ? #"{"ok":false,"error":"contract_version_invalid"}"# : json))
    }
}

final class AlarmDevicesClientTests: XCTestCase {
    private let target = AlarmDevicesAPIStub.target

    func testBothCallsUseTheSessionBearerAndTheDevicesContract() async throws {
        let transport = DevicesTransport()
        let client = APIClient(transport: transport)
        transport.json = """
        {"devices":[{"device_id":"test-phone","username":"test-user","device_name":"Synthetic Phone","platform":null,
        "state":null,"last_seen_at":null,"enrolled_at":1799000000.0,"silent":false}],"silent_device_threshold_s":604800}
        """
        let devices = try await client.alarmDevices(at: target)
        XCTAssertEqual(devices.map(\.deviceId), ["test-phone"])
        transport.json = #"{"ok":true,"device_id":"test-phone","username":"test-user","effective_armed":true}"#
        let result = try await client.unenrollAlarmDevice(id: "test-phone", at: target)
        XCTAssertTrue(result.effectiveArmed)
        transport.json = """
        {"mode":"auto","mode_set_by":"test-user","mode_set_at":1800000000.5,"effective_armed":true,
         "household":"empty","members":[],"last_event":null}
        """
        _ = try await client.alarmStatus(at: target)

        let records = transport.records
        XCTAssertEqual(records.map(\.method), [.get, .post, .get])
        XCTAssertEqual(records.map(\.path), ["/api/alarm/devices", "/api/alarm/devices/unenroll", "/api/alarm/status"])
        XCTAssertEqual(records.map(\.contract), ["0.107.0", "0.94.0", "0.104.0"], "Each call names its own")
        XCTAssertTrue(records.allSatisfy { $0.authorization == "Bearer v2.devices.session" && $0.cookie == nil })
        XCTAssertEqual(records[0].body, [:])
        XCTAssertEqual(records[1].body, ["device_id": "test-phone"])
        XCTAssertEqual(records[1].contentType, "application/json")
    }

    func testAnOlderHestiaIsAskedAgainWithTheContractThatItKnows() async throws {
        let transport = DevicesTransport()
        transport.onlyContract = "0.94.0"
        transport.json = """
        {"devices":[{"device_id":"test-phone","username":"test-user","device_name":"Synthetic Phone","platform":null,
        "state":null,"last_seen_at":null,"enrolled_at":1799000000.0,"silent":false}],"silent_device_threshold_s":604800}
        """
        let devices = try await APIClient(transport: transport).alarmDevices(at: target)
        XCTAssertEqual(devices.map(\.deviceId), ["test-phone"])
        XCTAssertNil(devices.first?.pairingEndDate)
        XCTAssertEqual(transport.records.map(\.contract), ["0.107.0", "0.94.0"])
        XCTAssertTrue(transport.records.allSatisfy { $0.method == .get && $0.path == "/api/alarm/devices" })
    }

    func testFailuresMapBeforeDecoding() async throws {
        let cases: [(Int, String, String?, AlarmAPIError)] = [
            (404, "Not Found", nil, .unavailable),
            (404, #"{"ok":false,"error":"not_found"}"#, nil, .unavailable),
            (404, #"{"ok":false,"error":"alarm_event_missing"}"#, nil, .unavailable),
            (400, #"{"ok":false,"error":"contract_version_invalid"}"#, nil, .unavailable),
            (400, #"{"ok":false,"error":"alarm_invalid_request"}"#, nil, .rejected),
            (501, "{}", nil, .unavailable),
            (401, #"{"ok":false,"error":"auth_unauthenticated"}"#, nil, .unauthorized),
            (403, #"{"ok":false,"error":"auth_forbidden"}"#, nil, .forbidden),
            (429, #"{"ok":false,"error":"alarm_rate_limited"}"#, "7", .rateLimited(retryAfter: 7)),
            (503, #"{"ok":false,"error":"alarm_unavailable"}"#, nil, .transient),
            (500, "{}", nil, .transient),
            (200, "not json", nil, .transient),
        ]
        for (status, json, retryAfter, expected) in cases {
            let transport = DevicesTransport()
            transport.status = status
            transport.json = json
            transport.retryAfter = retryAfter
            let client = APIClient(transport: transport)
            do {
                _ = try await client.alarmDevices(at: target)
                XCTFail("list \(status) should throw")
            } catch {
                XCTAssertEqual(error as? AlarmAPIError, expected, "list \(status) \(json)")
            }
            do {
                _ = try await client.unenrollAlarmDevice(id: "test-phone", at: target)
                XCTFail("unenroll \(status) should throw")
            } catch {
                XCTAssertEqual(error as? AlarmAPIError, expected, "unenroll \(status) \(json)")
            }
            XCTAssertEqual(transport.records.count, expected == .unavailable ? 3 : 2,
                           "Only the list is asked again, and only by its older contract")
        }
    }

    func testOnlyAnUnenrollTreatsAMissingDeviceAsGone() async throws {
        let transport = DevicesTransport()
        transport.status = 404
        transport.json = #"{"ok":false,"error":"alarm_device_missing"}"#
        let client = APIClient(transport: transport)
        do {
            _ = try await client.unenrollAlarmDevice(id: "test-phone", at: target)
            XCTFail("Should throw")
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, .notFound)
        }
        do {
            _ = try await client.acknowledgeAlarmEvent(id: "e1", at: target)
            XCTFail("Should throw")
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, .unavailable)
        }
    }

    func testANetworkFailureIsRetryableAndACancellationStaysOne() async throws {
        let transport = DevicesTransport()
        let client = APIClient(transport: transport)
        transport.error = URLError(.notConnectedToInternet)
        do {
            _ = try await client.alarmDevices(at: target)
            XCTFail("Should throw")
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, .transient)
        }
        transport.error = URLError(.cancelled)
        do {
            _ = try await client.unenrollAlarmDevice(id: "test-phone", at: target)
            XCTFail("Should throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testNothingIsSentWithoutABearer() async throws {
        let transport = DevicesTransport()
        let client = APIClient(transport: transport)
        do {
            _ = try await client.alarmDevices(at: AlarmSessionTarget(origin: AlarmDevicesAPIStub.origin, token: ""))
            XCTFail("Should throw")
        } catch {
            XCTAssertEqual(error as? AlarmAPIError, .unauthorized)
        }
        XCTAssertTrue(transport.records.isEmpty)
    }
}

// MARK: - App

@MainActor
final class AlarmDevicesAppTests: XCTestCase {
    private struct Harness {
        let app: AppState
        let api: AlarmDevicesAPIStub
        let mock: MockHestiaAPI
    }

    private static func capabilities(control: Bool, manager: Bool = true) -> Capabilities {
        var installation: Set<Permission> = [.alarmView]
        if control { installation.insert(.alarmControl) }
        if manager { installation.insert(.systemManageUsers) }
        return Capabilities(user: "test-user", installation: installation)
    }

    private func makeHarness(control: Bool) async throws -> Harness {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.alarm.devices.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: AlarmDevicesAPIStub.origin, actor: "test-user",
                                        token: AlarmDevicesAPIStub.target.token)
        let api = AlarmDevicesAPIStub()
        let mock = MockHestiaAPI()
        await mock.setFeatures(ServerFeatures(authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false,
                                              supportsAlarmMemberAccess: true))
        await mock.setCapabilities(Self.capabilities(control: control))
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore(nil), serverURL: { AlarmDevicesAPIStub.origin })
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session,
                           events: { _ in AsyncStream { $0.finish() } }, alarmAPI: api)
        await app.connect()
        return Harness(app: app, api: api, mock: mock)
    }

    func testTheDevicesRequireAlarmControlAndUseTheSessionTarget() async throws {
        let viewer = try await makeHarness(control: false)
        let readOnly = try XCTUnwrap(viewer.app.makeAlarmStore())
        XCTAssertFalse(readOnly.showsPresenceDevices)
        XCTAssertEqual(readOnly.devices?.canManage, false)

        let manager = try await makeHarness(control: true)
        let alarm = try XCTUnwrap(manager.app.makeAlarmStore())
        XCTAssertTrue(alarm.canControl)
        XCTAssertTrue(alarm.showsPresenceDevices)
        let devices = try XCTUnwrap(alarm.devices)
        XCTAssertTrue(devices.canManage)
        await manager.api.setList(.success([AlarmDevicesAPIStub.device("test-phone")]))
        await devices.load()
        XCTAssertEqual(devices.devices?.map(\.deviceId), ["test-phone"])
        let targets = await manager.api.targets
        XCTAssertEqual(targets, [AlarmDevicesAPIStub.target])
        manager.app.closeAlarm()
        XCTAssertFalse(devices.isCleared, "The devices belong to the session, not the sheet")
        XCTAssertTrue(manager.app.makeAlarmStore()?.devices === devices)
    }

    func testARemovalReadsTheAlarmStatusAgain() async throws {
        let harness = try await makeHarness(control: true)
        let alarm = try XCTUnwrap(harness.app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        await alarm.load()
        XCTAssertEqual(alarm.status?.effectiveArmed, false)
        await harness.api.setUnenroll(.success(true))
        await devices.confirmRemoval(AlarmDevicesAPIStub.device("test-phone"))?.value
        try await waitUntil("armed on the alarm screen") { alarm.status?.effectiveArmed == true }
    }

    func testARefusedAlarmReadAlsoClosesTheOpenDeviceList() async throws {
        let harness = try await makeHarness(control: true)
        let alarm = try XCTUnwrap(harness.app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        let phone = AlarmDevicesAPIStub.device("test-phone")
        await harness.api.setList(.success([phone]))
        await alarm.load()
        await devices.load()
        devices.requestRemoval(phone)
        XCTAssertTrue(devices.isConfirmingRemoval)

        await harness.mock.setHoldCapabilities()
        await harness.api.setStatusError(.forbidden)
        await alarm.load()
        try await waitUntil("check held") { await harness.mock.isCapabilitiesHeld }
        XCTAssertFalse(devices.canManage, "The rows are hidden")
        XCTAssertEqual(devices.notice, .forbidden)
        XCTAssertNil(devices.pendingRemoval)
        XCTAssertNil(devices.confirmRemoval(phone))
        let posts = await harness.api.calls.filter { $0.hasPrefix("POST") }
        XCTAssertEqual(posts, [])

        await harness.api.setStatusError(nil)
        await harness.mock.releaseCapabilities()
        try await waitUntil("offered again") { devices.canManage }
        XCTAssertNil(devices.notice)
        XCTAssertEqual(devices.devices, [phone])
        XCTAssertNil(devices.pendingRemoval)
    }

    func testAListThatArrivesDuringARefusalIsShownAfterIt() async throws {
        let harness = try await makeHarness(control: true)
        let alarm = try XCTUnwrap(harness.app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        let phone = AlarmDevicesAPIStub.device("test-phone")
        await alarm.load()
        await harness.api.setList(.success([phone]))
        await harness.api.holdList()
        let list = Task { await devices.load() }
        try await waitUntil("list held") { await harness.api.isListWaiting }
        await harness.mock.setHoldCapabilities()
        await harness.api.setStatusError(.forbidden)
        await alarm.load()
        try await waitUntil("check held") { await harness.mock.isCapabilitiesHeld }
        await harness.api.releaseList()
        await list.value
        XCTAssertFalse(devices.canManage, "Still hidden")
        XCTAssertEqual(devices.notice, .forbidden)
        XCTAssertNil(devices.failure)

        // Closing and reopening the screen does not end the refusal, nor does a read before the check.
        harness.app.closeAlarm()
        let reopened = try XCTUnwrap(harness.app.makeAlarmStore())
        XCTAssertTrue(reopened.devices === devices)
        XCTAssertEqual(reopened.failure, .forbidden)
        XCTAssertFalse(reopened.canControl)
        XCTAssertFalse(devices.canManage)
        await harness.api.setStatusError(nil)
        await reopened.load()
        XCTAssertNil(reopened.status)
        XCTAssertFalse(devices.canManage)

        await harness.mock.releaseCapabilities()
        try await waitUntil("offered again") { devices.canManage }
        XCTAssertNotNil(reopened.status)
        XCTAssertNil(reopened.failure)
        XCTAssertEqual(devices.devices, [phone])
        XCTAssertNil(devices.notice)
    }

    func testARefusedModeChangeKeepsARemovalConfirmationOpen() async throws {
        let harness = try await makeHarness(control: true)
        let alarm = try XCTUnwrap(harness.app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        await alarm.load()
        devices.requestRemoval(AlarmDevicesAPIStub.device("test-phone"))
        await harness.api.setModeError(.forbidden)
        let before = await harness.mock.capabilityRequests.count
        await alarm.setMode(.armed)
        XCTAssertEqual(alarm.failure, .modeRefused)
        try await waitUntil("grants rechecked") { await harness.mock.capabilityRequests.count > before }
        XCTAssertTrue(devices.isConfirmingRemoval)
    }

    func testAPendingChoiceDoesNotComeBackWithTheGrant() async throws {
        let harness = try await makeHarness(control: true)
        let app = harness.app
        let alarm = try XCTUnwrap(app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        await alarm.load()
        alarm.requestMode(.armed)
        alarm.requestLeaveOut(.init(username: "gone", leftOut: true))
        devices.requestRemoval(AlarmDevicesAPIStub.device("test-phone"))
        XCTAssertTrue(alarm.isConfirming && alarm.isConfirmingLeaveOut && devices.isConfirmingRemoval)
        await harness.mock.setCapabilities(Self.capabilities(control: false))
        await app.refresh()
        await harness.mock.setCapabilities(Self.capabilities(control: true))
        await app.refresh()
        XCTAssertTrue(alarm.canControl && devices.canManage)
        XCTAssertNil(alarm.pendingConfirmation)
        XCTAssertNil(alarm.pendingLeaveOut)
        XCTAssertNil(devices.pendingRemoval)
    }

    func testLosingUserManagementClosesTheDeviceListAndDiscardsItsPendingRead() async throws {
        let harness = try await makeHarness(control: true)
        let app = harness.app
        let alarm = try XCTUnwrap(app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        let phone = AlarmDevicesAPIStub.device("test-phone")
        await alarm.load()
        await harness.api.setList(.success([phone]))
        await devices.load()
        XCTAssertEqual(devices.devices, [phone])
        devices.requestRemoval(phone)
        XCTAssertTrue(devices.isConfirmingRemoval)
        await harness.api.holdList()
        let read = Task { await devices.load() }
        try await waitUntil("device list in flight") { await harness.api.isListWaiting }

        await harness.mock.setCapabilities(Self.capabilities(control: true, manager: false))
        await app.refresh()
        XCTAssertFalse(devices.hasManagementAccess, "The open device screen observes this change and dismisses")
        XCTAssertFalse(alarm.showsPresenceDevices)
        XCTAssertFalse(devices.isLoading)
        XCTAssertNil(devices.devices)
        XCTAssertNil(devices.pendingRemoval)
        XCTAssertNil(devices.confirmRemoval(phone))
        XCTAssertFalse(alarm.isCleared)
        XCTAssertNotNil(alarm.status)
        XCTAssertTrue(alarm.canControl)
        XCTAssertTrue(app.showsAlarmPushSettings)

        await harness.mock.setCapabilities(Self.capabilities(control: true))
        await app.refresh()
        await harness.api.releaseList()
        await read.value
        XCTAssertTrue(alarm.showsPresenceDevices)
        XCTAssertNil(devices.devices, "A response from before the withdrawal cannot repopulate the list")
        XCTAssertNil(devices.pendingRemoval)
        await devices.load()
        XCTAssertEqual(devices.devices, [phone])
    }

    func testLosingUserManagementDiscardsTheResultOfAnInFlightRemoval() async throws {
        let harness = try await makeHarness(control: true)
        let app = harness.app
        let alarm = try XCTUnwrap(app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        let phone = AlarmDevicesAPIStub.device("test-phone")
        await harness.api.setList(.success([phone]))
        await devices.reload()
        await harness.api.setUnenroll(.success(true))
        await harness.api.holdUnenroll()
        let removal = try XCTUnwrap(devices.confirmRemoval(phone))
        try await waitUntil("unenroll in flight") { await harness.api.isUnenrollWaiting }

        await harness.mock.setCapabilities(Self.capabilities(control: true, manager: false))
        await app.refresh()
        XCTAssertFalse(devices.canManage)
        XCTAssertNil(devices.devices)
        XCTAssertFalse(devices.armedByRemoval)

        await harness.mock.setCapabilities(Self.capabilities(control: true))
        await app.refresh()
        XCTAssertTrue(devices.canManage)
        XCTAssertNil(devices.confirmRemoval(phone), "The first removal is still in flight")
        await harness.api.releaseUnenroll()
        await removal.value

        XCTAssertNil(devices.removing)
        XCTAssertNil(devices.devices)
        XCTAssertFalse(devices.armedByRemoval)
        let calls = await harness.api.calls
        XCTAssertEqual(calls, ["GET devices", "POST unenroll test-phone"])
    }

    func testARefusedListRechecksAccessAndTheNoticeClearsOnRegrant() async throws {
        let harness = try await makeHarness(control: true)
        let app = harness.app
        let alarm = try XCTUnwrap(app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        await alarm.load()
        await harness.api.setList(.failure(.forbidden))
        await harness.mock.setCapabilities(Self.capabilities(control: false))
        await harness.mock.setHoldCapabilities()
        await devices.load()
        XCTAssertEqual(devices.failure, .forbidden)
        XCTAssertNil(devices.devices)
        XCTAssertEqual(devices.failure?.message.key, "You don’t have access to presence devices.")
        try await waitUntil("capability recheck in flight") { await harness.mock.isCapabilitiesHeld }
        await harness.mock.releaseCapabilities()
        try await waitUntil("control removed") { !app.canControlAlarm }
        XCTAssertFalse(devices.canManage)
        XCTAssertEqual(devices.notice, .forbidden)
        XCTAssertFalse(alarm.isCleared, "The rest of the alarm screen stays")
        XCTAssertNotNil(alarm.status)
        XCTAssertTrue(app.canViewAlarm)
        XCTAssertEqual(app.phase, .ready)

        await harness.mock.setCapabilities(Self.capabilities(control: true))
        await app.refresh()
        XCTAssertTrue(devices.canManage, "The re-grant takes effect before the next list request")
        XCTAssertNil(devices.notice)
        XCTAssertNil(devices.devices)
    }

    func testAFailedRemovalNoticeDoesNotReturnOnRegrant() async throws {
        let harness = try await makeHarness(control: true)
        let app = harness.app
        let alarm = try XCTUnwrap(app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        let phone = AlarmDevicesAPIStub.device("test-phone")
        await harness.api.setList(.success([phone]))
        await devices.reload()
        await harness.api.setUnenroll(.failure(.transient))
        await devices.confirmRemoval(phone)?.value
        XCTAssertEqual(devices.notice, .remove)

        await harness.mock.setCapabilities(Self.capabilities(control: true, manager: false))
        await app.refresh()
        XCTAssertFalse(devices.canManage)
        XCTAssertEqual(devices.notice, .forbidden)

        await harness.mock.setCapabilities(Self.capabilities(control: true))
        await app.refresh()
        XCTAssertTrue(devices.canManage)
        XCTAssertNil(devices.notice)
        await devices.reload()
        XCTAssertEqual(devices.devices, [phone])
        XCTAssertNil(devices.notice)
    }

    func testAnEndedSessionTakesTheUsualPathAndNeverSignsOut() async throws {
        let harness = try await makeHarness(control: true)
        let app = harness.app
        let alarm = try XCTUnwrap(app.makeAlarmStore())
        let devices = try XCTUnwrap(alarm.devices)
        await harness.api.setList(.success([AlarmDevicesAPIStub.device("test-phone")]))
        await devices.load()
        await harness.api.setUnenroll(.failure(.unauthorized))
        await harness.api.holdUnenroll()
        let removal = try XCTUnwrap(devices.confirmRemoval(AlarmDevicesAPIStub.device("test-phone")))
        try await waitUntil("in flight") { await harness.api.isUnenrollWaiting }
        app.closeAlarm()
        await harness.api.releaseUnenroll()
        await removal.value
        XCTAssertEqual(app.phase, .needsAuth)
        XCTAssertTrue(alarm.isCleared)
        XCTAssertTrue(devices.isCleared)
        XCTAssertNil(devices.removing)
        let logouts = await harness.mock.logoutCredentials
        XCTAssertEqual(logouts, [], "A 401 is not a sign-out")
    }
}

// MARK: - Strings

@MainActor
final class AlarmDevicesStringsTests: XCTestCase {
    /// Every string the presence-devices screen shows.
    private var keys: [String] {
        [
            "Presence devices",
            "No devices report presence yet.",
            "Last seen %@",
            "Pairing valid until %@",
            "Unpair and pair again",
            "Silent",
            "Remove",
            "Remove this device?",
            "In automatic mode, the alarm may arm right away. To report presence again, reporting must be turned on again on the device.",
            "The alarm is now armed.",
            AlarmPresentation.deviceState(nil).key,
        ] + [AlarmDevicesStore.Failure.load, .remove, .unsupported, .forbidden, .rateLimited].map(\.message.key)
    }

    func testEveryStringIsTranslatedInAll45Locales() throws {
        let languages = SettingsView.languages
        XCTAssertEqual(languages.count, 45)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Vesta/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        XCTAssertEqual(Set(keys).count, 16)
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            XCTAssertEqual(Set(localizations.keys), Set(languages), key)
            for language in languages {
                let unit = ((localizations[language] as? [String: Any])?["stringUnit"]) as? [String: Any]
                let value = try XCTUnwrap(unit?["value"] as? String, "\(language): \(key)")
                XCTAssertEqual(unit?["state"] as? String, "translated", "\(language): \(key)")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language): \(key)")
                XCTAssertEqual(value.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count,
                               "\(language): \(key)")
                if language == "sr-Latn" {
                    XCTAssertFalse(value.unicodeScalars.contains { (0x0400...0x052F).contains($0.value) },
                                   "sr-Latn is written in Latin script: \(key)")
                }
            }
        }
    }
}
