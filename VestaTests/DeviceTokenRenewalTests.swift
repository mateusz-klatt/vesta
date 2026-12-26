import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
@testable import Vesta

private let renewalOrigin = URL(string: "https://hestia.example")!
private let renewalOwnerKey = String(repeating: "A", count: 43)

private actor RenewalFeaturesTransport: ClientTransport {
    let status: Int
    let body: String?
    private(set) var lastVersion: String?

    init(status: Int, body: String?) {
        self.status = status
        self.body = body
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL,
              operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        lastVersion = request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!]
        var response = HTTPResponse(status: .init(code: status))
        guard let body = self.body else { return (response, nil) }
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(body))
    }
}

private actor RenewalPairingStub: DevicePairingAPI {
    struct Call: Equatable, Sendable {
        let priorToken: String?
        let presenceOptIn: Bool
        let contractVersion: String?
    }

    private(set) var calls: [Call] = []
    private var replies: [Result<ExchangedDeviceToken, DeviceExchangeError>]
    private let onExchange: (@MainActor @Sendable () -> Void)?

    init(_ replies: [Result<ExchangedDeviceToken, DeviceExchangeError>],
         onExchange: (@MainActor @Sendable () -> Void)? = nil) {
        self.replies = replies
        self.onExchange = onExchange
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken,
                           presenceOptIn: presenceOptIn, contractVersion: nil)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool, contractVersion: String?) async throws -> ExchangedDeviceToken {
        calls.append(.init(priorToken: priorToken?.token, presenceOptIn: presenceOptIn, contractVersion: contractVersion))
        if let onExchange { await onExchange() }
        switch replies.removeFirst() {
        case .success(let token): return token
        case .failure(let error): throw error
        }
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {}
}

@MainActor
final class DeviceTokenRenewalTests: XCTestCase {
    private static func makeToken(_ token: String, tokenID: String, presence: Bool,
                                  retired: Bool? = nil, renewalPrior: StoredDeviceRenewalPrior? = nil) -> StoredReceiptDeviceToken {
        var perms = ["budget.view", "budget.receipts.add", "budget.receipts.view", "budget.receipts.edit"]
        if presence { perms.append("presence.report") }
        return StoredReceiptDeviceToken(
            server: renewalOrigin,
            provenance: .exchanged,
            actor: "owner",
            owner: "owner",
            ownerKey: renewalOwnerKey,
            issuedPermissions: perms,
            lastUsableCeiling: ["budget.receipts.add", "budget.receipts.edit", "budget.receipts.view", "budget.view"],
            deviceScope: .device,
            retired: retired,
            renewalPrior: renewalPrior,
            credential: ReceiptDeviceToken(token: token, tokenID: tokenID, expiresAt: .string("2027-03-01T00:00:00Z"))
        )
    }

    private static func makeExchanged(_ token: String, tokenID: String, presence: Bool) -> ExchangedDeviceToken {
        var perms = ["budget.view", "budget.receipts.add", "budget.receipts.view", "budget.receipts.edit"]
        if presence { perms.append("presence.report") }
        return ExchangedDeviceToken(
            credential: ReceiptDeviceToken(token: token, tokenID: tokenID, expiresAt: .string("2027-03-01T00:00:00Z")),
            scope: .device,
            actor: "owner",
            owner: "owner",
            ownerKey: renewalOwnerKey,
            issuedPermissions: perms
        )
    }

    private static func makeCapabilities() -> Capabilities {
        Capabilities(
            user: "owner",
            installation: [.presenceReport],
            ownBudget: .init(permissions: [.budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit],
                             canView: true, canUseReceipts: true, canManageDevices: false),
            delegatedReceipts: nil,
            delegatedBudget: nil
        )
    }

    private static func makeFeatures() -> ServerFeatures {
        ServerFeatures(authContract: 2, features: [.capabilities, .deviceExchange, .budgetNativeRead], qrOrigin: nil, isLegacy: false)
    }

    private func makePairing(api: RenewalPairingStub, store: MemoryDeviceTokenStore) throws -> (ReceiptPairing, BoundSession) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.renewal.\(UUID())"))
        let sessionStore = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                                  keychain: TestSessionKeychain())
        try sessionStore.commitAuthoritative(origin: renewalOrigin, actor: "owner", token: "v2.synthetic.session")
        let session = try XCTUnwrap(sessionStore.currentSnapshot())
        let pairing = ReceiptPairing(api: api, store: store, serverURL: { renewalOrigin })
        pairing.bindSessionStore(sessionStore)
        pairing.setServerFeatures(Self.makeFeatures(), capabilities: Self.makeCapabilities())
        return (pairing, session)
    }

    func testProbeDeviceTokenRenewalRetrySends0126AndFailsClosed() async {
        let cases: [(Int, String?, Bool)] = [
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_renewal_retry":true}"#, true),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_renewal_retry":false}"#, false),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null}"#, false),
            (200, #"{"auth_contract":2,"features":["capabilities","device_exchange"],"qr_origin":null,"device_token_renewal_retry":"true"}"#, false),
            (200, #"{"auth_contract":2,"features":["capabilities"],"qr_origin":null,"device_token_renewal_retry":true}"#, false),
            (503, nil, false),
        ]
        for (status, body, expected) in cases {
            let transport = RenewalFeaturesTransport(status: status, body: body)
            let client = APIClient(transport: transport)
            let supported = await client.probeDeviceTokenRenewalRetry(on: renewalOrigin)
            let version = await transport.lastVersion
            XCTAssertEqual(version, DeviceRenewalContract.version)
            XCTAssertEqual(supported, expected)
        }
    }

    func testExpiredTokenRetainsRetiredPriorAndRenewsUnder0126WithNewTokenID() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true)
        let store = MemoryDeviceTokenStore(old)
        let stub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-new", tokenID: "slot-new", presence: true))])
        let (pairing, session) = try makePairing(api: stub, store: store)
        pairing.renewalRetryEnabled = true

        XCTAssertEqual(pairing.handleTokenRejection(old, status: 401, code: "device_token_expired"), .retired)
        XCTAssertEqual(pairing.status, .pairAgain)
        XCTAssertNil(try pairing.currentActiveToken())
        XCTAssertNil(pairing.presenceCredential(for: session))
        XCTAssertEqual(try store.load()?.retired, true)

        var dropped = false
        let installed = try await pairing.exchange(
            session: session, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: true, endedPresenceAllowed: true,
            onPresenceDropped: { _ in dropped = true }
        )
        XCTAssertTrue(installed)
        XCTAssertFalse(dropped)
        let calls = await stub.calls
        XCTAssertEqual(calls, [.init(priorToken: "hdt1.synthetic-old", presenceOptIn: true, contractVersion: DeviceRenewalContract.version)])
        let saved = try XCTUnwrap(try store.load())
        XCTAssertEqual(saved.credential.token, "hdt1.synthetic-new")
        XCTAssertEqual(saved.credential.tokenID, "slot-new")
        XCTAssertEqual(saved.renewalPrior?.credential.token, "hdt1.synthetic-old")

        // First invalid before acceptance retries saved ended prior once; second invalid quarantines.
        XCTAssertEqual(pairing.handleTokenRejection(saved, status: 401, code: "device_token_invalid"), .retired)
        XCTAssertEqual(try store.load()?.credential.token, "hdt1.synthetic-old")
        XCTAssertEqual(try store.load()?.retired, true)

        pairing.confirmTokenAccepted(saved)
        // Re-save accepted successor directly to test clearing renewalPrior.
        try store.save(saved)
        pairing.confirmTokenAccepted(saved)
        XCTAssertNil(try store.load()?.renewalPrior)
    }

    func testDroppedPresenceMarksRemovedAndPriorInvalidFallsBackWithoutOptIn() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true, retired: true)
        let droppedStore = MemoryDeviceTokenStore(old)
        let droppedStub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-nopres", tokenID: "slot-new", presence: false))])
        let (droppedPairing, droppedSession) = try makePairing(api: droppedStub, store: droppedStore)

        var droppedCount = 0
        _ = try await droppedPairing.exchange(
            session: droppedSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: true, endedPresenceAllowed: true,
            onPresenceDropped: { _ in droppedCount += 1 }
        )
        XCTAssertEqual(droppedCount, 1)

        let invalidStore = MemoryDeviceTokenStore(old)
        let invalidStub = RenewalPairingStub([
            .failure(.http(status: 409, code: "device_token_prior_invalid")),
            .success(Self.makeExchanged("hdt1.synthetic-fresh", tokenID: "slot-fresh", presence: false)),
        ])
        let (invalidPairing, invalidSession) = try makePairing(api: invalidStub, store: invalidStore)

        var invalidDropped = 0
        _ = try await invalidPairing.exchange(
            session: invalidSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: true, endedPresenceAllowed: true,
            onPresenceDropped: { _ in invalidDropped += 1 }
        )
        XCTAssertEqual(invalidDropped, 1)
        let calls = await invalidStub.calls
        XCTAssertEqual(calls, [
            .init(priorToken: "hdt1.synthetic-old", presenceOptIn: true, contractVersion: DeviceRenewalContract.version),
            .init(priorToken: nil, presenceOptIn: false, contractVersion: nil),
        ])
    }

    func testPre0126LeavesPriorTokenNil() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true, retired: true)
        let store = MemoryDeviceTokenStore(old)
        let stub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-fresh", tokenID: "slot-fresh", presence: true))])
        let (pairing, session) = try makePairing(api: stub, store: store)

        _ = try await pairing.exchange(
            session: session, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: false, endedPresenceAllowed: true
        )
        let calls = await stub.calls
        XCTAssertEqual(calls.first?.priorToken, nil)
    }

    func testEligibleActiveExcludesRetiredTokenOnManualExchange() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true, retired: true)
        let store = MemoryDeviceTokenStore(old)
        let stub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-fresh", tokenID: "slot-fresh", presence: true))])
        let (pairing, session) = try makePairing(api: stub, store: store)

        _ = try await pairing.exchange(
            session: session, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .manual, presenceOptIn: true,
            allowEndedPrior: false, endedPresenceAllowed: true
        )
        let calls = await stub.calls
        XCTAssertEqual(calls.first?.priorToken, nil)
    }

    func testRetriedRenewalPriorsKeyedByPriorTokenAndClearedOnSessionChange() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true, retired: true)
        let prior = StoredDeviceRenewalPrior(old)
        let saved1 = Self.makeToken("hdt1.synthetic-succ-1", tokenID: "slot-new", presence: true, renewalPrior: prior)
        let saved2 = Self.makeToken("hdt1.synthetic-succ-2", tokenID: "slot-new", presence: true, renewalPrior: prior)
        let store = MemoryDeviceTokenStore(saved1)
        let stub = RenewalPairingStub([])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.renewal.\(UUID())"))
        let sessionStore = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: defaults),
                                                  keychain: TestSessionKeychain())
        try sessionStore.commitAuthoritative(origin: renewalOrigin, actor: "owner", token: "v2.synthetic.session1")
        let pairing = ReceiptPairing(api: stub, store: store, serverURL: { renewalOrigin })
        pairing.bindSessionStore(sessionStore)
        pairing.setServerFeatures(Self.makeFeatures(), capabilities: Self.makeCapabilities())

        XCTAssertEqual(pairing.handleTokenRejection(saved1, status: 401, code: "device_token_invalid"), .retired)
        XCTAssertEqual(try store.load()?.credential.token, "hdt1.synthetic-old")
        XCTAssertEqual(try store.load()?.retired, true)

        try store.save(saved2)
        XCTAssertEqual(pairing.handleTokenRejection(saved2, status: 401, code: "device_token_invalid"), .rollback)

        try sessionStore.commitAuthoritative(origin: renewalOrigin, actor: "owner", token: "v2.synthetic.session2")
        pairing.renewalRetryEnabled = true
        pairing.setServerFeatures(Self.makeFeatures(), capabilities: Self.makeCapabilities())
        XCTAssertFalse(pairing.renewalRetryEnabled)
        try store.save(saved2)
        XCTAssertEqual(pairing.handleTokenRejection(saved2, status: 401, code: "device_token_invalid"), .retired)
    }

    func testPendingRetiredPriorClearedOnDowngradeRevocationAndDetachment() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true)

        // Feature downgrade clears pendingRetiredPrior and renewalRetryEnabled
        let downgradeStore = MemoryDeviceTokenStore(old)
        let downgradeStub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-fresh", tokenID: "slot-new", presence: true))])
        let (downgradePairing, downgradeSession) = try makePairing(api: downgradeStub, store: downgradeStore)
        XCTAssertEqual(downgradePairing.handleTokenRejection(old, status: 401, code: "device_token_expired"), .retired)
        XCTAssertNil(try downgradeStore.load())
        downgradePairing.renewalRetryEnabled = true
        let noExchange = ServerFeatures(authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false)
        downgradePairing.setServerFeatures(noExchange, capabilities: Self.makeCapabilities())
        XCTAssertFalse(downgradePairing.renewalRetryEnabled)
        downgradePairing.setServerFeatures(Self.makeFeatures(), capabilities: Self.makeCapabilities())
        _ = try await downgradePairing.exchange(
            session: downgradeSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: true, endedPresenceAllowed: true
        )
        let downgradeCalls = await downgradeStub.calls
        XCTAssertEqual(downgradeCalls.first?.priorToken, nil)

        // Revocation clears pendingRetiredPrior
        let revokeStore = MemoryDeviceTokenStore(old)
        let revokeStub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-fresh", tokenID: "slot-new", presence: true))])
        let (revokePairing, revokeSession) = try makePairing(api: revokeStub, store: revokeStore)
        XCTAssertEqual(revokePairing.handleTokenRejection(old, status: 401, code: "device_token_expired"), .retired)
        try revokeStore.save(old)
        XCTAssertEqual(revokePairing.handleTokenRejection(old, status: 401, code: "device_token_revoked"), .retired)
        _ = try await revokePairing.exchange(
            session: revokeSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: true, endedPresenceAllowed: true
        )
        let revokeCalls = await revokeStub.calls
        XCTAssertEqual(revokeCalls.first?.priorToken, nil)

        // Detachment clears pendingRetiredPrior
        let detachStore = MemoryDeviceTokenStore(old)
        let detachStub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-fresh", tokenID: "slot-new", presence: true))])
        let (detachPairing, detachSession) = try makePairing(api: detachStub, store: detachStore)
        XCTAssertEqual(detachPairing.handleTokenRejection(old, status: 401, code: "device_token_expired"), .retired)
        try detachStore.save(old)
        _ = detachPairing.finishStagedDetachment(old)
        _ = try await detachPairing.exchange(
            session: detachSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
            nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
            allowEndedPrior: true, endedPresenceAllowed: true
        )
        let detachCalls = await detachStub.calls
        XCTAssertEqual(detachCalls.first?.priorToken, nil)
    }

    func testPersistsRetiredPriorBeforeExchangeAndSaveFailureSkipsPresenceDrop() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true)
        let store = MemoryDeviceTokenStore(old)
        var persistedBeforeExchange: StoredReceiptDeviceToken?
        let stub = RenewalPairingStub(
            [.success(Self.makeExchanged("hdt1.synthetic-new", tokenID: "slot-new", presence: false))],
            onExchange: {
                persistedBeforeExchange = store.load()
                store.failNextSave()
            }
        )
        let (pairing, session) = try makePairing(api: stub, store: store)
        XCTAssertEqual(pairing.handleTokenRejection(old, status: 401, code: "device_token_expired"), .retired)
        XCTAssertNil(store.load())

        var dropped = false
        do {
            _ = try await pairing.exchange(
                session: session, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
                nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
                allowEndedPrior: true, endedPresenceAllowed: true,
                onPresenceDropped: { _ in dropped = true }
            )
            XCTFail("Expected storage error")
        } catch DevicePairingError.storage {
            // expected
        } catch {
            XCTFail("Expected DevicePairingError.storage, got \(error)")
        }
        XCTAssertEqual(persistedBeforeExchange?.credential.token, "hdt1.synthetic-old")
        XCTAssertEqual(persistedBeforeExchange?.retired, true)
        XCTAssertFalse(dropped)
        XCTAssertEqual(store.loadUntrustedExchangeTokens().map(\.credential.token), ["hdt1.synthetic-new"])
    }

    func testRetiredPriorCodableStatusBindingMatchesActiveAndSignOutClear() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true, retired: true)
        let saved = Self.makeToken("hdt1.synthetic-new", tokenID: "slot-new", presence: true,
                                   renewalPrior: StoredDeviceRenewalPrior(old))
        let encoded = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(StoredReceiptDeviceToken.self, from: encoded)
        XCTAssertEqual(decoded, saved)

        // Foreign retired token on same origin with another actor does not show .pairAgain
        let foreignRetired = StoredReceiptDeviceToken(
            server: renewalOrigin, provenance: .exchanged, actor: "other", owner: "other",
            ownerKey: renewalOwnerKey, issuedPermissions: ["budget.view"],
            lastUsableCeiling: ["budget.view"], deviceScope: .device, retired: true,
            credential: ReceiptDeviceToken(token: "hdt1.synthetic-foreign", tokenID: "slot-f", expiresAt: .string("2027-03-01T00:00:00Z"))
        )
        let foreignStore = MemoryDeviceTokenStore(foreignRetired)
        let (foreignPairing, _) = try makePairing(api: RenewalPairingStub([]), store: foreignStore)
        foreignPairing.setServerFeatures(Self.makeFeatures(), capabilities: Self.makeCapabilities())
        XCTAssertEqual(foreignPairing.status, .notPaired)

        // matchesActiveCredential ignores retired token, and endSession clears retired token bound to session
        let store = MemoryDeviceTokenStore(old)
        let (pairing, session) = try makePairing(api: RenewalPairingStub([]), store: store)
        XCTAssertFalse(pairing.matchesActiveCredential(old))
        pairing.endSession(session)
        XCTAssertNil(store.load())
    }

    func testAutomaticAndRefreshRecoverPersistedRetiredPriorAndNarrowDowngradesAndLoginSkipsRevoke() async throws {
        let old = Self.makeToken("hdt1.synthetic-old", tokenID: "slot-old", presence: true, retired: true)
        for reason in [ReceiptPairing.ExchangeReason.automatic, .refresh] {
            let store = MemoryDeviceTokenStore(old)
            let stub = RenewalPairingStub([.success(Self.makeExchanged("hdt1.synthetic-recovered", tokenID: "slot-new", presence: true))])
            let (pairing, session) = try makePairing(api: stub, store: store)
            XCTAssertTrue(pairing.hasPendingRetiredRenewal(for: session))
            _ = try await pairing.exchange(
                session: session, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
                nativeBudgetEnabled: true, reason: reason, presenceOptIn: true,
                allowEndedPrior: true, endedPresenceAllowed: true
            )
            let calls = await stub.calls
            XCTAssertEqual(calls, [.init(priorToken: "hdt1.synthetic-old", presenceOptIn: true, contractVersion: DeviceRenewalContract.version)])
        }

        // narrowServerFeatures without .deviceExchange clears pendingRetiredPrior, resets flag, bumps revision
        let narrowStore = MemoryDeviceTokenStore(Self.makeToken("hdt1.synthetic-live", tokenID: "slot-live", presence: true))
        let (narrowPairing, narrowSession) = try makePairing(api: RenewalPairingStub([]), store: narrowStore)
        XCTAssertEqual(narrowPairing.handleTokenRejection(narrowStore.load()!, status: 401, code: "device_token_expired"), .retired)
        narrowPairing.renewalRetryEnabled = true
        let revisionBefore = narrowPairing.authorizationRevision
        narrowPairing.narrowServerFeatures(ServerFeatures(authContract: 2, features: [.capabilities], qrOrigin: nil, isLegacy: false))
        XCTAssertFalse(narrowPairing.renewalRetryEnabled)
        XCTAssertFalse(narrowPairing.hasPendingRetiredRenewal(for: narrowSession))
        XCTAssertNotEqual(narrowPairing.authorizationRevision, revisionBefore)

        // Account switch in prepareForLogin returns retired token for local clear without queuing revocation
        let switchStore = MemoryDeviceTokenStore(old)
        let (switchPairing, oldSession) = try makePairing(api: RenewalPairingStub([]), store: switchStore)
        let newDefaults = try XCTUnwrap(UserDefaults(suiteName: "vesta.renewal.switch.\(UUID())"))
        let newSessionStore = CredentialSessionStore(backendURLStore: BackendURLStore(userDefaults: newDefaults),
                                                     keychain: TestSessionKeychain())
        try newSessionStore.commitAuthoritative(origin: renewalOrigin, actor: "other", token: "v2.synthetic.other")
        let newSession = try XCTUnwrap(newSessionStore.currentSnapshot())
        let staged = try switchPairing.prepareForLogin(from: oldSession, to: newSession)
        XCTAssertEqual(staged?.retired, true)
        XCTAssertTrue(switchStore.loadPendingRevocations().isEmpty)
        _ = switchPairing.finishStagedDetachment(staged)
        XCTAssertNil(switchStore.load())

        // Saved device-limit allows negotiated retired-prior recovery on .automatic and .refresh, and blocks without 0.126.0
        for reason in [ReceiptPairing.ExchangeReason.automatic, .refresh] {
            let limitStore = MemoryDeviceTokenStore(old)
            let limitStub = RenewalPairingStub([
                .failure(.http(status: 409, code: "device_token_limit_reached")),
                .success(Self.makeExchanged("hdt1.synthetic-after-slot", tokenID: "slot-new", presence: true)),
            ])
            let (limitPairing, limitSession) = try makePairing(api: limitStub, store: limitStore)
            XCTAssertEqual(limitPairing.pendingRetiredRenewalToken(for: limitSession), "hdt1.synthetic-old")
            do {
                _ = try await limitPairing.exchange(
                    session: limitSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
                    nativeBudgetEnabled: true, reason: .retired, presenceOptIn: true,
                    allowEndedPrior: true, endedPresenceAllowed: true
                )
                XCTFail("Expected deviceLimit")
            } catch {}
            XCTAssertNotNil(limitPairing.deviceLimit)
            let blocked = try await limitPairing.exchange(
                session: limitSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
                nativeBudgetEnabled: true, reason: reason, presenceOptIn: true,
                allowEndedPrior: false, endedPresenceAllowed: true
            )
            XCTAssertFalse(blocked)
            let recovered = try await limitPairing.exchange(
                session: limitSession, capabilities: Self.makeCapabilities(), deviceName: "Vesta iOS",
                nativeBudgetEnabled: true, reason: reason, presenceOptIn: true,
                allowEndedPrior: true, endedPresenceAllowed: true
            )
            XCTAssertTrue(recovered)
            XCTAssertNil(limitPairing.pendingRetiredRenewalToken(for: limitSession))
        }
    }

    func testPresenceReporterCallsOnInvalidOnlyForInvalidInForeground() async throws {
        let target = PresenceReportTarget(
            origin: renewalOrigin,
            credential: ReceiptDeviceToken(token: "hdt1.synthetic-new", tokenID: "slot-new", expiresAt: .string("2027-03-01T00:00:00Z"))
        )

        // .unauthorized (e.g. device_token_revoked) must NOT fire onInvalid even in foreground
        let revokedStore = MemoryPresenceHomeStore()
        revokedStore.isEnabled = true
        try revokedStore.saveHome(HomeLocation(latitude: 10.0, longitude: 20.0))
        let revokedReporter = PresenceReporter(api: RenewalPresenceStub(failure: .unauthorized),
                                               location: RenewalPresenceLocation(), store: revokedStore,
                                               backgroundTasks: RenewalBackgroundTasks(),
                                               sleep: { _ in try Task.checkCancellation() })
        revokedReporter.target = { target }
        revokedReporter.isAllowed = { true }
        var revokedInvalidCalls = 0
        revokedReporter.onInvalid = { _ in revokedInvalidCalls += 1 }
        revokedReporter.enterForeground()
        revokedReporter.handle(.entered)
        for _ in 0..<100 where !revokedReporter.reportingRefused {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(revokedReporter.reportingRefused)
        XCTAssertEqual(revokedInvalidCalls, 0)

        // .invalid (device_token_invalid) fires onInvalid only in foreground
        let api = RenewalPresenceStub(failure: .invalid)
        let store = MemoryPresenceHomeStore()
        store.isEnabled = true
        try store.saveHome(HomeLocation(latitude: 10.0, longitude: 20.0))
        let reporter = PresenceReporter(api: api, location: RenewalPresenceLocation(), store: store,
                                        backgroundTasks: RenewalBackgroundTasks(),
                                        sleep: { _ in try Task.checkCancellation() })
        reporter.target = { target }
        reporter.isAllowed = { true }
        var invalidCalls = 0
        reporter.onInvalid = { _ in invalidCalls += 1 }

        reporter.handle(.exited)
        for _ in 0..<100 where !reporter.reportingRefused {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(reporter.reportingRefused)
        XCTAssertEqual(invalidCalls, 0)

        reporter.enterForeground()
        reporter.handle(.entered)
        for _ in 0..<100 where invalidCalls == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(invalidCalls, 1)
    }
}

private actor RenewalPresenceStub: PresenceReportingAPI {
    let failure: PresenceReportFailure

    init(failure: PresenceReportFailure) {
        self.failure = failure
    }

    func reportPresence(_ state: ReportedPresence, to target: PresenceReportTarget,
                        timeout: TimeInterval) async throws -> AlarmPresenceResultWire {
        throw failure
    }
}

@MainActor
private final class RenewalPresenceLocation: PresenceLocationProviding {
    var authorization: PresenceLocationAuthorization { .always }
    var monitoredHome: HomeLocation? { nil }
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?
    func requestWhenInUse() {}
    func requestAlways() {}
    func currentLocation() async throws -> HomeLocation { throw PresenceLocationError.unavailable }
    func startMonitoring(home: HomeLocation, radius: Double) {}
    func stopMonitoring() {}
    func requestState() {}
}

@MainActor
private final class RenewalBackgroundTasks: PresenceBackgroundTaskRunning {
    var isInBackground: Bool { true }
    func beginBackgroundTask(expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        UIBackgroundTaskIdentifier(rawValue: 1)
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {}
}
