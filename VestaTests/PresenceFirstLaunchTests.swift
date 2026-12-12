import CoreLocation
import Foundation
import XCTest
@testable import Vesta

private enum ColdLaunchPresenceFixture {
    static let origin = URL(string: "https://hestia.example")!
    static let home = HomeLocation(latitude: 10, longitude: 20)
    static let target = PresenceReportTarget(origin: origin, credential: fakeDeviceToken)
    static let features = ServerFeatures(
        authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil, isLegacy: false
    )
}

@MainActor
final class PresenceFirstLaunchTests: XCTestCase {
    private struct Harness {
        let app: AppState
        let api: LaunchPresenceAPI
        let location: LaunchPresenceLocation
        let mock: MockHestiaAPI
    }

    private func makeHarness(
        capabilities: Capabilities = .init(user: "owner", installation: [.presenceReport]),
        location: LaunchPresenceLocation = LaunchPresenceLocation(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> Harness {
        let origin = ColdLaunchPresenceFixture.origin
        let binding = PresenceBinding(origin: origin, actor: "owner")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.launch.\(UUID())"))
        let session = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                             keychain: TestSessionKeychain())
        try session.commitAuthoritative(origin: origin, actor: "owner", token: "fake-session")
        let tokens = MemoryDeviceTokenStore(StoredReceiptDeviceToken(
            server: origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: String(repeating: "p", count: 43), issuedPermissions: [Permission.presenceReport.rawValue],
            deviceScope: .device, credential: fakeDeviceToken
        ))
        let pairing = ReceiptPairing(api: InertLaunchPairingAPI(), store: tokens, serverURL: { origin })
        let api = LaunchPresenceAPI()
        let store = MemoryPresenceHomeStore()
        store.update {
            $0.isEnabled = true
            $0.binding = binding
            $0.account = binding.accountDigest
        }
        try store.saveHome(ColdLaunchPresenceFixture.home)
        let presence = PresenceReporter(api: api, location: location, store: store, sleep: sleep)
        let mock = MockHestiaAPI()
        await mock.setFeatures(ColdLaunchPresenceFixture.features)
        await mock.setCapabilities(capabilities)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session,
                           events: { _ in AsyncStream { $0.finish() } }, presence: presence)
        return Harness(app: app, api: api, location: location, mock: mock)
    }

    func testColdLaunchSamplesAwayBeforeDiscoveryFinishes() async throws {
        let capabilities = Capabilities(user: "owner", installation: [.presenceReport, .iocView])
        let location = LaunchPresenceLocation(alreadyMonitoring: ColdLaunchPresenceFixture.home)
        let harness = try await makeHarness(capabilities: capabilities, location: location)
        harness.location.answer = .away
        await harness.mock.setDiscovery(.init(
            devices: .init(), globals: .init(), irButtons: [],
            klima: .init(file: "test.ir", powerOn: .init(), presets: []),
            klimaState: .init(mode: "cool", power: false, temp: 20), mode: "standalone",
            ruleVocab: .init(cmpOps: [], conditionTypes: [], frameActionOps: [], modes: [],
                             presenceEvents: [], stateFields: .init(), sunEvents: [], triggerTypes: []),
            summary: .init(confirmed: 0, total: 0, unknown: 0), targetMode: "standalone"
        ))
        await harness.mock.setHoldDiscovery()
        let launch = Task { await harness.app.bootstrap() }
        do {
            try await waitUntil("discovery held") { await harness.mock.isDiscoveryHeld }
            XCTAssertEqual(harness.location.stateRequests, 1)
        } catch {
            launch.cancel()
            await harness.mock.releaseDiscovery()
            throw error
        }
        await harness.mock.releaseDiscovery()
        await launch.value
        XCTAssertEqual(harness.app.phase, .ready)
        try await assertColdLaunchAway(harness)
    }

    func testColdLaunchSamplesAwayWithAnExpiredSession() async throws {
        let harness = try await makeHarness()
        harness.location.answer = .away
        await harness.mock.setCapabilitiesError(.unauthorized)

        await harness.app.bootstrap()

        XCTAssertEqual(harness.app.phase, .needsAuth)
        try await assertColdLaunchAway(harness)
    }

    func testColdLaunchOfflineDeliversThePendingSampleOnForeground() async throws {
        let harness = try await makeHarness(sleep: { _ in })
        harness.location.answer = .away
        await harness.mock.setProbeError(URLError(.notConnectedToInternet))
        let offlineAttempts = PresenceReporter.maxRetryAttempts + 1
        await harness.api.fail(with: Array(repeating: .retryable(delay: nil), count: offlineAttempts))
        await harness.api.hold()

        await harness.app.bootstrap()

        XCTAssertEqual(harness.app.phase, .failed(.offline))
        try await waitUntil("first offline attempt held") { await harness.api.isHeld }
        XCTAssertEqual(harness.app.presence.unsentState, .away)
        XCTAssertNil(harness.app.presence.lastReported)
        harness.app.enterBackground()
        await harness.api.release()
        try await waitUntil("offline attempts exhausted") { await harness.api.states.count == offlineAttempts }
        // Let the last failure return to the reporter before simulating reconnection.
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(harness.app.presence.unsentState, .away)
        await harness.mock.setFeatures(ColdLaunchPresenceFixture.features)
        harness.app.enterForeground()

        try await assertColdLaunchAway(harness, attempts: Array(repeating: .away, count: offlineAttempts + 1))
    }

    func testColdLaunchSamplesAwayWhenDiscoveryFails() async throws {
        let capabilities = Capabilities(user: "owner", installation: [.presenceReport, .iocView])
        let harness = try await makeHarness(capabilities: capabilities)
        harness.location.answer = .away
        await harness.mock.setDiscoveryError(APIError.http(503))

        await harness.app.bootstrap()

        XCTAssertEqual(harness.app.phase, .failed(.http(503)))
        try await assertColdLaunchAway(harness)
    }

    private func assertColdLaunchAway(_ harness: Harness, attempts: [ReportedPresence] = [.away]) async throws {
        XCTAssertEqual(harness.location.stateRequests, 1)
        try await waitUntil("away accepted") { harness.app.presence.lastReported == .away }
        XCTAssertNil(harness.app.presence.unsentState)
        let calls = await harness.api.states
        let targets = await harness.api.targets
        XCTAssertEqual(calls, attempts)
        XCTAssertEqual(targets, Array(repeating: ColdLaunchPresenceFixture.target, count: attempts.count))
    }

    func testInitialAlwaysAnnouncementDoesNotTriggerAnotherSample() {
        let manager = LaunchRegionManager()
        manager.status = .authorizedAlways
        let provider = CoreLocationPresenceProvider(manager: manager)
        var events: [PresenceLocationEvent] = []
        provider.onEvent = { events.append($0) }

        provider.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(events, [])

        manager.status = .authorizedWhenInUse
        provider.locationManagerDidChangeAuthorization(manager)
        manager.status = .authorizedAlways
        provider.locationManagerDidChangeAuthorization(manager)
        provider.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(events, [.authorizationChanged(.whenInUse), .authorizationChanged(.always)])
    }

    func testUnidentifiedMonitoringFailureClearsDeferredState() throws {
        let manager = LaunchRegionManager()
        let provider = CoreLocationPresenceProvider(manager: manager)
        var events: [PresenceLocationEvent] = []
        provider.onEvent = { events.append($0) }
        provider.startMonitoring(home: ColdLaunchPresenceFixture.home, radius: 150)
        provider.requestState()
        let region = try XCTUnwrap(manager.requested.first)

        provider.locationManager(manager, monitoringDidFailFor: nil, withError: CLError(.regionMonitoringFailure))

        XCTAssertNil(provider.currentIdentifier)
        XCTAssertFalse(provider.hasDeferredStateRequest)
        XCTAssertEqual(manager.stopped, [region.identifier])
        XCTAssertEqual(events, [.monitoringFailed])
    }

    func testDelayedMonitoringRequestsStateAndKeepsTheRegion() throws {
        for identifiesRegion in [true, false] {
            let manager = LaunchRegionManager()
            let provider = CoreLocationPresenceProvider(manager: manager)
            var events: [PresenceLocationEvent] = []
            provider.onEvent = { events.append($0) }
            provider.startMonitoring(home: ColdLaunchPresenceFixture.home, radius: 150)
            provider.requestState()
            let region = try XCTUnwrap(manager.requested.first)

            provider.locationManager(manager, monitoringDidFailFor: identifiesRegion ? region : nil,
                                     withError: CLError(.regionMonitoringResponseDelayed))

            XCTAssertFalse(provider.hasDeferredStateRequest)
            XCTAssertEqual(manager.stateRequests, [region.identifier])
            provider.locationManager(manager, didExitRegion: region)
            provider.locationManager(manager, didDetermineState: .outside, for: region)
            provider.locationManager(manager, didStartMonitoringFor: region)
            XCTAssertEqual(manager.stateRequests, [region.identifier])
            XCTAssertEqual(manager.requested, [region])
            XCTAssertTrue(manager.stopped.isEmpty)
            XCTAssertEqual(events, [.exited, .determined(.away)])
        }
    }

    func testStateRequestFailureWithoutALocationWaiterEndsTheSample() throws {
        let manager = LaunchRegionManager()
        let provider = CoreLocationPresenceProvider(manager: manager)
        var events: [PresenceLocationEvent] = []
        provider.onEvent = { events.append($0) }
        provider.startMonitoring(home: ColdLaunchPresenceFixture.home, radius: 150)
        let region = try XCTUnwrap(manager.requested.first)
        provider.locationManager(manager, didStartMonitoringFor: region)
        provider.requestState()

        provider.locationManager(manager, didFailWithError: CLError(.locationUnknown))
        provider.locationManager(manager, didFailWithError: CLError(.locationUnknown))

        XCTAssertEqual(events, [.determined(nil)])
        XCTAssertEqual(provider.currentIdentifier, region.identifier)
        provider.requestState()
        XCTAssertEqual(manager.stateRequests, [region.identifier, region.identifier])
    }
}

@MainActor
private final class LaunchPresenceLocation: PresenceLocationProviding {
    let authorization = PresenceLocationAuthorization.always
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?
    var monitoredHome: HomeLocation?
    var answer: ReportedPresence?
    private(set) var stateRequests = 0

    init(alreadyMonitoring: HomeLocation? = nil) { monitoredHome = alreadyMonitoring }
    func requestWhenInUse() {}
    func requestAlways() {}
    func currentLocation() async throws -> HomeLocation { throw PresenceLocationError.unavailable }
    func startMonitoring(home: HomeLocation, radius: Double) { monitoredHome = home }
    func stopMonitoring() { monitoredHome = nil }
    func requestState() {
        stateRequests += 1
        if let answer { onEvent?(.determined(answer)) }
    }
}

private final class LaunchRegionManager: CLLocationManager {
    var status: CLAuthorizationStatus = .notDetermined
    override var authorizationStatus: CLAuthorizationStatus { status }
    override var monitoredRegions: Set<CLRegion> { [] }
    var requested: [CLRegion] = []
    var stopped: [String] = []
    var stateRequests: [String] = []
    override func startMonitoring(for region: CLRegion) { requested.append(region) }
    override func stopMonitoring(for region: CLRegion) { stopped.append(region.identifier) }
    override func requestState(for region: CLRegion) { stateRequests.append(region.identifier) }
}

private actor LaunchPresenceAPI: PresenceReportingAPI {
    private var calls: [(ReportedPresence, PresenceReportTarget)] = []
    private var failures: [PresenceReportFailure] = []
    private var holdNext = false
    private var gate: CheckedContinuation<Void, Never>?

    var states: [ReportedPresence] { calls.map(\.0) }
    var targets: [PresenceReportTarget] { calls.map(\.1) }
    var isHeld: Bool { gate != nil }

    func hold() { holdNext = true }
    func fail(with failures: [PresenceReportFailure]) { self.failures = failures }

    func release() {
        gate?.resume()
        gate = nil
    }

    func reportPresence(_ state: ReportedPresence, to target: PresenceReportTarget) async throws -> AlarmPresenceResultWire {
        calls.append((state, target))
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        if !failures.isEmpty { throw failures.removeFirst() }
        return AlarmPresenceResultWire(ok: true, deviceId: target.credential.tokenID,
                                       state: .away, reportedAt: 1, effectiveArmed: false)
    }
}

private struct InertLaunchPairingAPI: DevicePairingAPI {
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        XCTFail("An already enrolled iPhone does not need to pair")
        throw URLError(.unsupportedURL)
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {
        XCTFail("Launch must leave the device token enrolled")
    }
}
