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
    static let discovery = Components.Schemas.Discovery(
        devices: .init(), globals: .init(), irButtons: [],
        klima: .init(file: "test.ir", powerOn: .init(), presets: []),
        klimaState: .init(mode: "cool", power: false, temp: 20), mode: "standalone",
        ruleVocab: .init(cmpOps: [], conditionTypes: [], frameActionOps: [], modes: [],
                         presenceEvents: [], stateFields: .init(), sunEvents: [], triggerTypes: []),
        summary: .init(confirmed: 0, total: 0, unknown: 0), targetMode: "standalone"
    )
}

@MainActor
final class PresenceFirstLaunchTests: XCTestCase {
    private struct Harness {
        let app: AppState
        let api: LaunchPresenceAPI
        let location: LaunchPresenceLocation
        let mock: MockHestiaAPI
        let assertions: FakeBackgroundTasks
    }

    private func makeHarness(
        capabilities: Capabilities = .init(user: "owner", installation: [.presenceReport]),
        location: LaunchPresenceLocation = LaunchPresenceLocation(),
        pairingAPI: any DevicePairingAPI = InertLaunchPairingAPI(),
        hasToken: Bool = true,
        issued: [Permission] = [.presenceReport],
        interruptedClear: Bool = false,
        configurePresence: (inout PresenceDeviceRecord) -> Void = { _ in },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> Harness {
        let origin = ColdLaunchPresenceFixture.origin
        let binding = PresenceBinding(origin: origin, actor: "owner")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.presence.launch.\(UUID())"))
        let keychain = TestSessionKeychain()
        let backend = BackendURLStore(userDefaults: defaults)
        let session = CredentialSessionStore(backendURLStore: backend, keychain: keychain)
        try session.commitAuthoritative(origin: origin, actor: "owner", token: "fake-session")
        if interruptedClear { try keychain.delete(.authoritative) }
        let tokens = MemoryDeviceTokenStore(hasToken ? StoredReceiptDeviceToken(
            server: origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: String(repeating: "p", count: 43), issuedPermissions: issued.map(\.rawValue),
            deviceScope: .device, credential: fakeDeviceToken
        ) : nil)
        let pairing = ReceiptPairing(api: pairingAPI, store: tokens, serverURL: { origin })
        let api = LaunchPresenceAPI()
        let store = MemoryPresenceHomeStore()
        store.update {
            $0.isEnabled = true
            $0.binding = binding
            $0.account = binding.accountDigest
            configurePresence(&$0)
        }
        try store.saveHome(ColdLaunchPresenceFixture.home)
        let assertions = FakeBackgroundTasks()
        let presence = PresenceReporter(api: api, location: location, store: store,
                                        backgroundTasks: assertions, sleep: sleep)
        let mock = MockHestiaAPI()
        await mock.setFeatures(ColdLaunchPresenceFixture.features)
        await mock.setCapabilities(capabilities)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session,
                           events: { _ in AsyncStream { $0.finish() } }, presence: presence)
        return Harness(app: app, api: api, location: location, mock: mock, assertions: assertions)
    }

    func testColdLaunchSamplesAwayBeforeDiscoveryFinishes() async throws {
        let capabilities = Capabilities(user: "owner", installation: [.presenceReport, .iocView])
        let location = LaunchPresenceLocation(alreadyMonitoring: ColdLaunchPresenceFixture.home)
        let harness = try await makeHarness(capabilities: capabilities, location: location)
        harness.location.answer = .away
        await harness.mock.setDiscovery(ColdLaunchPresenceFixture.discovery)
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

    func testFailedLaunchForegroundWaitsForFreshPlaceBeforeSending() async throws {
        try await assertForegroundReplacesOfflinePlace(with: .away, reported: .away)
    }

    func testFailedLaunchForegroundFallsBackToPendingPlaceAndSkipsLocalBackoff() async throws {
        try await assertForegroundReplacesOfflinePlace(with: nil, reported: .home)
    }

    private func assertForegroundReplacesOfflinePlace(with fresh: ReportedPresence?,
                                                       reported: ReportedPresence) async throws {
        let retrySleep = SleepGate()
        let harness = try await makeHarness(sleep: { try await retrySleep.sleep($0) })
        harness.location.answer = .home
        await harness.mock.setProbeError(URLError(.notConnectedToInternet))
        await harness.api.fail(with: [.retryable(delay: nil)])
        await harness.api.hold()

        await harness.app.bootstrap()

        XCTAssertEqual(harness.app.phase, .failed(.offline))
        do {
            try await waitUntil("first offline attempt held") { await harness.api.isHeld }
            XCTAssertEqual(harness.app.presence.unsentState, .home)
            harness.app.enterBackground()
            await harness.api.release()
            try await waitUntil("offline retry pause held") { await retrySleep.pending == 1 }
            harness.location.answer = nil
            harness.app.enterForeground()
            XCTAssertEqual(harness.location.stateRequests, 2)
            harness.app.presence.deliverPending()
            XCTAssertEqual(harness.assertions.began.count, 1, "A delivery trigger must wait for the fresh answer")
            harness.location.onEvent?(.determined(fresh))
            try await waitUntil("place accepted without releasing the offline pause") {
                harness.app.presence.lastReported == reported
            }
            let calls = await harness.api.states
            XCTAssertEqual(calls, [.home, reported])
        } catch {
            harness.app.enterBackground()
            await harness.api.release()
            await retrySleep.releaseAll()
            throw error
        }
    }

    func testFailedLaunchForegroundSamplesWhenTheOfflineSampleWasUnknown() async throws {
        let harness = try await makeHarness()
        await harness.mock.setProbeError(URLError(.notConnectedToInternet))
        await harness.app.bootstrap()
        harness.location.onEvent?(.determined(nil))
        XCTAssertEqual(harness.app.phase, .failed(.offline))
        XCTAssertNil(harness.app.presence.unsentState)
        await harness.api.hold()

        harness.app.enterForeground()

        XCTAssertEqual(harness.location.stateRequests, 2)
        harness.location.onEvent?(.determined(.away))
        do {
            try await waitUntil("first usable sample sent") { await harness.api.isHeld }
        } catch {
            await harness.api.release()
            throw error
        }
        let calls = await harness.api.states
        XCTAssertEqual(calls, [.away])
        await harness.api.release()
        try await waitUntil("foreground sample accepted") { harness.app.presence.lastReported == .away }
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

    func testColdLaunchSamplesAgainAfterInstallingAUsableToken() async throws {
        for hasToken in [true, false] {
            let pairing = HeldLaunchPairingAPI()
            let capabilities = Capabilities(
                user: "owner", installation: [.presenceReport, .iocView],
                ownBudget: .init(permissions: [.budgetReceiptsAdd], canView: true,
                                 canUseReceipts: true, canManageDevices: true)
            )
            let harness = try await makeHarness(capabilities: capabilities, pairingAPI: pairing, hasToken: hasToken)
            harness.location.answer = hasToken ? .home : nil
            if hasToken { await harness.api.fail(with: [.unauthorized]) }
            await harness.mock.setDiscovery(ColdLaunchPresenceFixture.discovery)
            await harness.mock.setHoldDiscovery()
            let launch = Task { await harness.app.bootstrap() }

            do {
                try await waitUntil("discovery held before the exchange") { await harness.mock.isDiscoveryHeld }
                if hasToken {
                    try await waitUntil("old token refusal cleared the sample") { harness.app.presence.reportingRefused }
                } else {
                    harness.location.onEvent?(.determined(nil))
                }
                XCTAssertNil(harness.app.presence.unsentState)
                await harness.mock.releaseDiscovery()
                try await waitUntil("automatic exchange held") { await pairing.isHeld }
                harness.location.answer = .away
                await pairing.release()
                await launch.value
                XCTAssertEqual(harness.location.stateRequests, 2)
                try await waitUntil("away accepted with the installed token") { harness.app.presence.lastReported == .away }
                let targets = await harness.api.targets
                XCTAssertEqual(targets.map(\.credential), hasToken ? [fakeDeviceToken, pairing.replacement] : [pairing.replacement])
            } catch {
                launch.cancel()
                await harness.mock.releaseDiscovery()
                await pairing.release()
                await launch.value
                throw error
            }
        }
    }

    func testColdLaunchReplacesATokenThatHasEnded() async throws {
        // Nothing but the refused report asks for another token: this one has every permission the account can give it.
        let pairing = HeldLaunchPairingAPI()
        let capabilities = Capabilities(
            user: "owner", installation: [.presenceReport, .iocView],
            ownBudget: .init(permissions: [.budgetReceiptsAdd], canView: true,
                             canUseReceipts: true, canManageDevices: true)
        )
        let harness = try await makeHarness(capabilities: capabilities, pairingAPI: pairing,
                                            issued: [.budgetReceiptsAdd, .presenceReport])
        harness.location.answer = .home
        await harness.api.fail(with: [.expired])
        await harness.mock.setDiscovery(ColdLaunchPresenceFixture.discovery)
        await harness.mock.setHoldDiscovery()
        harness.app.enterForeground()
        let launch = Task { await harness.app.bootstrap() }

        do {
            try await waitUntil("discovery held") { await harness.mock.isDiscoveryHeld }
            try await waitUntil("the token has ended") { harness.app.presence.reportingRefused }
            XCTAssertEqual(harness.app.phase, .connecting)
            await harness.mock.releaseDiscovery()
            try await waitUntil("fresh exchange held") { await pairing.isHeld }
            await pairing.release()
            await launch.value
            try await waitUntil("home accepted with the fresh token") { harness.app.presence.lastReported == .home }
            let targets = await harness.api.targets
            XCTAssertEqual(targets.map(\.credential), [fakeDeviceToken, pairing.replacement])
        } catch {
            launch.cancel()
            await harness.mock.releaseDiscovery()
            await pairing.release()
            await launch.value
            throw error
        }
    }

    func testColdLaunchReportsAfterAUserRefreshOverlapsTokenInstall() async throws {
        let pairing = HeldLaunchPairingAPI()
        let capabilities = Capabilities(
            user: "owner", installation: [.presenceReport],
            ownBudget: .init(permissions: [.budgetReceiptsAdd], canView: true,
                             canUseReceipts: true, canManageDevices: true)
        )
        let harness = try await makeHarness(capabilities: capabilities, pairingAPI: pairing)
        let launch = Task { await harness.app.bootstrap() }

        do {
            try await waitUntil("automatic exchange held") { await pairing.isHeld }
            harness.location.onEvent?(.determined(nil))
            await harness.app.refresh()
            XCTAssertNil(harness.app.presence.unsentState)
            XCTAssertEqual(harness.location.stateRequests, 1)
            let before = await harness.api.targets
            XCTAssertTrue(before.isEmpty)

            harness.location.answer = .away
            await pairing.release()
            await launch.value
            try await waitUntil("launch reported on the installed bearer") { harness.app.presence.lastReported == .away }
            XCTAssertEqual(harness.location.stateRequests, 2)
            let after = await harness.api.targets
            XCTAssertEqual(after.map(\.credential), [pairing.replacement])
        } catch {
            launch.cancel()
            await pairing.release()
            await launch.value
            throw error
        }
    }

    func testInterruptedExpirySamplesBeforeTheSignedOutProbeCompletes() async throws {
        let harness = try await makeHarness(interruptedClear: true)
        harness.location.answer = .away
        await harness.mock.setHoldProbe()
        let launch = Task { await harness.app.bootstrap() }
        do {
            try await waitUntil("signed-out probe held") { await harness.mock.isProbeHeld }
            XCTAssertEqual(harness.app.phase, .needsAuth)
            try await assertColdLaunchAway(harness)
        } catch {
            launch.cancel()
            await harness.mock.releaseProbe()
            throw error
        }
        await harness.mock.releaseProbe()
        await launch.value
    }

    func testFailedLoginChecksRespectSignOutOptOutAndUnpair() async throws {
        for (interruptedClear, hasToken, configure) in [
            (true, true, { (record: inout PresenceDeviceRecord) in record.binding = nil }),
            (false, true, { (record: inout PresenceDeviceRecord) in record.isEnabled = false }),
            (false, false, { (record: inout PresenceDeviceRecord) in record.isUnpaired = true })
        ] {
            let harness = try await makeHarness(hasToken: hasToken, interruptedClear: interruptedClear,
                                                configurePresence: configure)
            harness.location.answer = .away
            await harness.mock.setProbeError(URLError(.notConnectedToInternet))
            await harness.app.bootstrap()
            harness.app.enterForeground()

            XCTAssertEqual(harness.location.stateRequests, 0)
            XCTAssertNil(harness.app.presence.unsentState)
            XCTAssertTrue(harness.assertions.began.isEmpty)
        }
    }

    func testColdLaunchAndExpiredSessionForegroundRespectPendingWithdrawal() async throws {
        let binding = PresenceBinding(origin: ColdLaunchPresenceFixture.origin, actor: "owner")
        let pending = PendingPresenceWithdrawal(id: UUID(), binding: binding)
        let harness = try await makeHarness(configurePresence: { record in
            record = PresenceDeviceRecord(pendingWithdrawal: pending)
        })
        harness.location.answer = .away

        await harness.app.bootstrap()
        XCTAssertEqual(harness.app.phase, .ready)
        await harness.mock.setCapabilitiesError(.unauthorized)
        await harness.app.refresh()
        XCTAssertEqual(harness.app.phase, .needsAuth)
        harness.app.enterForeground()
        harness.location.onEvent?(.determined(.away))

        XCTAssertEqual(harness.app.presence.pendingWithdrawal, pending)
        XCTAssertEqual(harness.location.stateRequests, 0)
        XCTAssertNil(harness.app.presence.unsentState)
        let reports = await harness.api.states
        XCTAssertTrue(reports.isEmpty)
    }

    func testSignOutWhileLoginCheckIsHeldPreventsTheLateFailureFromSampling() async throws {
        let harness = try await makeHarness(pairingAPI: HeldLaunchPairingAPI())
        harness.location.answer = .away
        await harness.mock.setHoldProbe()
        await harness.mock.setProbeError(URLError(.notConnectedToInternet))
        let launch = Task { await harness.app.bootstrap() }
        do {
            try await waitUntil("login check held") { await harness.mock.isProbeHeld }
            let signedOut = await harness.app.signOut()
            XCTAssertTrue(signedOut)
        } catch {
            launch.cancel()
            await harness.mock.releaseProbe()
            throw error
        }
        await harness.mock.releaseProbe()
        await launch.value

        XCTAssertEqual(harness.app.phase, .needsAuth)
        XCTAssertEqual(harness.location.stateRequests, 0)
        XCTAssertTrue(harness.assertions.began.isEmpty)
    }

    private func assertColdLaunchAway(_ harness: Harness) async throws {
        XCTAssertEqual(harness.location.stateRequests, 1)
        try await waitUntil("away accepted") { harness.app.presence.lastReported == .away }
        XCTAssertNil(harness.app.presence.unsentState)
        let calls = await harness.api.states
        let targets = await harness.api.targets
        XCTAssertEqual(calls, [.away])
        XCTAssertEqual(targets, [ColdLaunchPresenceFixture.target])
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

    func testSharedLocationFailureEndsBothTheHomeFixAndTheBackgroundStateRequest() async throws {
        let manager = LaunchRegionManager()
        let polls = SleepGate()
        let (reporter, provider) = try makeRegionReporter(manager: manager, polls: polls)
        let region = try XCTUnwrap(manager.requested.first)
        provider.locationManager(manager, didStartMonitoringFor: region)
        let wake = Task { await reporter.backgroundRefresh() }
        let fix = Task { try await provider.currentLocation() }
        do {
            try await waitUntil("home fix and background state request both outstanding") {
                let waiting = await polls.pending == 1
                return waiting && manager.homeFixRequests == 1 && manager.stateRequests == [region.identifier]
            }
        } catch {
            wake.cancel()
            provider.locationManager(manager, didFailWithError: CLError(.locationUnknown))
            await polls.releaseAll()
            throw error
        }
        provider.locationManager(manager, didFailWithError: CLError(.locationUnknown))
        await polls.releaseAll()
        let result = await wake.value
        XCTAssertTrue(result)
        do {
            _ = try await fix.value
            XCTFail("The home fix must fail too")
        } catch {
            XCTAssertEqual(error as? PresenceLocationError, .unavailable)
        }
    }

    func testUnidentifiedMonitoringFailureAfterStartAllowsTheBackgroundRefreshToFinish() async throws {
        for delayed in [false, true] {
            let manager = LaunchRegionManager()
            let polls = SleepGate()
            let (reporter, provider) = try makeRegionReporter(manager: manager, polls: polls)
            let first = try XCTUnwrap(manager.requested.first)
            let wake = Task { await reporter.backgroundRefresh() }
            do {
                try await waitUntil("background refresh waiting for registration") { await polls.pending == 1 }
                if delayed {
                    provider.locationManager(manager, monitoringDidFailFor: nil,
                                             withError: CLError(.regionMonitoringResponseDelayed))
                } else {
                    provider.locationManager(manager, didStartMonitoringFor: first)
                }
                XCTAssertEqual(manager.stateRequests, [first.identifier])

                provider.locationManager(manager, monitoringDidFailFor: nil, withError: CLError(.regionMonitoringFailure))

                let second = try XCTUnwrap(manager.requested.dropFirst().first)
                XCTAssertEqual(manager.stopped, [first.identifier])
                provider.locationManager(manager, didStartMonitoringFor: second)
                provider.locationManager(manager, didDetermineState: .outside, for: second)
            } catch {
                wake.cancel()
                await polls.releaseAll()
                throw error
            }
            await polls.releaseAll()
            let result = await wake.value
            XCTAssertTrue(result)
            XCTAssertEqual(manager.stateRequests, [first.identifier, try XCTUnwrap(provider.currentIdentifier)])
        }
    }

    private func makeRegionReporter(manager: LaunchRegionManager, polls: SleepGate) throws
        -> (PresenceReporter, CoreLocationPresenceProvider) {
        manager.status = .authorizedAlways
        let provider = CoreLocationPresenceProvider(manager: manager)
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(ColdLaunchPresenceFixture.home)
        let reporter = PresenceReporter(api: nil, location: provider, store: store, sleep: { try await polls.holdFirst($0) })
        reporter.isAllowed = { true }
        return (reporter, provider)
    }

    func testBackgroundRefreshWithNoRegisteredHomeDoesNotWaitForState() async throws {
        let location = LaunchPresenceLocation()
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(ColdLaunchPresenceFixture.home)
        let reporter = PresenceReporter(api: nil, location: location, store: store, sleep: { _ in
            XCTFail("There is no state request to wait for")
            throw CancellationError()
        })
        reporter.isAllowed = { true }
        // The home was readable on load, but the provider can no longer register it.
        store.clearHome()
        location.stopMonitoring()

        let result = await reporter.backgroundRefresh()

        XCTAssertTrue(result)
        XCTAssertEqual(location.stateRequests, 0)
    }

    func testBackgroundingProtectsTheSampleUntilItHandsOffToThePostingAssertion() async throws {
        let harness = try await makeHarness()
        harness.app.enterForeground()
        await harness.app.bootstrap()
        XCTAssertEqual(harness.location.stateRequests, 1)
        await harness.api.hold()

        harness.app.enterBackground()

        let sample = try XCTUnwrap(harness.assertions.began.first)
        let expireSample = try XCTUnwrap(harness.assertions.expire)
        XCTAssertTrue(harness.assertions.ended.isEmpty)
        harness.location.onEvent?(.determined(.away))
        do {
            try await waitUntil("POST held under its own assertion") { await harness.api.isHeld }
            let post = try XCTUnwrap(harness.assertions.began.dropFirst().first)
            XCTAssertEqual(harness.assertions.events, [.begin(sample), .begin(post), .end(sample)])
            expireSample()
            XCTAssertEqual(harness.assertions.ended, [sample])
        } catch {
            await harness.api.release()
            throw error
        }
        await harness.api.release()
        try await waitUntil("POST assertion ended") { harness.assertions.ended == harness.assertions.began }

        harness.app.presence.refresh()
        let secondSample = try XCTUnwrap(harness.assertions.began.last)
        XCTAssertFalse(harness.assertions.ended.contains(secondSample))
        let expireSecondSample = try XCTUnwrap(harness.assertions.expire)
        expireSecondSample()
        expireSecondSample()
        XCTAssertEqual(harness.assertions.ended, harness.assertions.began)
    }

    func testStateRequestOnAColdBackgroundWakeHasAnAssertionBeforeAnySceneEvent() async throws {
        let harness = try await makeHarness()
        harness.assertions.isInBackground = true

        await harness.app.bootstrap()

        XCTAssertEqual(harness.location.stateRequests, 1)
        let sample = try XCTUnwrap(harness.assertions.began.first)
        XCTAssertTrue(harness.assertions.ended.isEmpty)
        harness.location.onEvent?(.determined(nil))
        XCTAssertEqual(harness.assertions.ended, [sample])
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
    var homeFixRequests = 0
    override func startMonitoring(for region: CLRegion) { requested.append(region) }
    override func stopMonitoring(for region: CLRegion) { stopped.append(region.identifier) }
    override func requestState(for region: CLRegion) { stateRequests.append(region.identifier) }
    override func requestLocation() { homeFixRequests += 1 }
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
        holdNext = false
        gate?.resume()
        gate = nil
    }

    func reportPresence(
        _ state: ReportedPresence, to target: PresenceReportTarget, timeout: TimeInterval
    ) async throws -> AlarmPresenceResultWire {
        calls.append((state, target))
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        if !failures.isEmpty { throw failures.removeFirst() }
        return AlarmPresenceResultWire(ok: true, deviceId: target.credential.tokenID,
                                       state: state == .home ? .home : .away, reportedAt: 1, effectiveArmed: false)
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

private actor HeldLaunchPairingAPI: DevicePairingAPI {
    let replacement = ReceiptDeviceToken(token: "replacement-test-token", tokenID: fakeDeviceToken.tokenID,
                                         expiresAt: .string("fake-expiry"))
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    var isHeld: Bool { gate != nil }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        XCTAssertTrue(presenceOptIn)
        if !released { await withCheckedContinuation { gate = $0 } }
        return .init(credential: replacement, scope: .device, actor: "owner", owner: "owner",
                     ownerKey: String(repeating: "p", count: 43),
                     issuedPermissions: [Permission.presenceReport.rawValue, Permission.budgetReceiptsAdd.rawValue])
    }

    func release() {
        released = true
        gate?.resume()
        gate = nil
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {}
}
