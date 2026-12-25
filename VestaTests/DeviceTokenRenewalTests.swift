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

    init(_ replies: [Result<ExchangedDeviceToken, DeviceExchangeError>]) {
        self.replies = replies
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken,
                           presenceOptIn: presenceOptIn, contractVersion: nil)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool, contractVersion: String?) async throws -> ExchangedDeviceToken {
        calls.append(.init(priorToken: priorToken?.token, presenceOptIn: presenceOptIn, contractVersion: contractVersion))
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
}
