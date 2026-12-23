import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest
@testable import Vesta

private enum DelegatedFixture {
    static let origin = URL(string: "https://hestia.example")!
    static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
    static let ownerKey = String(repeating: "d", count: 43)
    static let altOwnerKey = String(repeating: "e", count: 43)

    static let baseFeatures = ServerFeatures(
        authContract: 2,
        features: [.capabilities, .deviceExchange, .budgetNativeRead],
        qrOrigin: nil,
        isLegacy: false
    )

    static var delegatedFeatures: ServerFeatures {
        var f = baseFeatures
        f.budgetDelegatedRead = true
        return f
    }

    static var fullFeatures: ServerFeatures {
        var f = delegatedFeatures
        f.receiptDeviceTransactionSearch = true
        f.receiptDeviceEvidence = true
        f.receiptDeviceTransactionPickerV2 = true
        f.receiptDeviceGroupDetail = true
        return f
    }

    static let ownerBudget = Capabilities(
        user: "owner",
        ownBudget: .init(
            permissions: [.budgetView, .budgetEdit, .budgetReceiptsAdd, .budgetReceiptsView,
                          .budgetReceiptsEdit, .budgetReceiptsMatch],
            canView: true,
            canUseReceipts: true,
            canManageDevices: true
        ),
        householdAvailable: true
    )

    static let delegatedReadOnly = Capabilities(
        user: "delegate",
        delegatedBudget: .init(permissions: [.budgetView], canView: true, canUseReceipts: false),
        householdAvailable: true
    )

    static let delegatedWithReceipts = Capabilities(
        user: "delegate",
        delegatedReceipts: .init(
            permissions: [.budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch],
            canUse: true
        ),
        delegatedBudget: .init(
            permissions: [.budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit,
                          .budgetReceiptsMatch],
            canView: true,
            canUseReceipts: true
        ),
        householdAvailable: true
    )

    static let receiptsOnly = Capabilities(
        user: "delegate",
        delegatedReceipts: .init(
            permissions: [.budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit],
            canUse: true
        ),
        householdAvailable: true
    )

    static func delegatedToken(
        permissions: [Permission] = [.budgetView],
        scope: DeviceTokenScope = .device,
        tokenID: String = fakeDeviceToken.tokenID,
        tokenValue: String = fakeDeviceToken.token
    ) -> StoredReceiptDeviceToken {
        let raw = permissions.map(\.rawValue)
        return StoredReceiptDeviceToken(
            server: origin,
            provenance: .exchanged,
            actor: "delegate",
            owner: "owner",
            ownerKey: ownerKey,
            issuedPermissions: raw,
            lastUsableCeiling: raw,
            deviceScope: scope,
            credential: ReceiptDeviceToken(token: tokenValue, tokenID: tokenID, expiresAt: .string("test-expiry"))
        )
    }

    static func statusWithoutRequestLimitsJSON() -> String {
        """
        {
          "status": [
            {
              "connection": "bank",
              "owner": "owner",
              "enabled": true,
              "paused": false,
              "control_version": 1,
              "selection_policy_version": 1,
              "configured_accounts": 1,
              "selected_accounts": 1,
              "transactions": 10,
              "unresolved": 0,
              "uncertain_transactions": 0,
              "offline_imports": 0,
              "offline_transactions": 0,
              "offline_unresolved": 0,
              "last_attempt": 1795556900,
              "last_success": 1795557000,
              "next_attempt": 0,
              "last_error": null,
              "failures": 0,
              "valid_until": null,
              "renewal_due": false,
              "accounts": [
                {
                  "id": "acc-1",
                  "enabled": true,
                  "configured": true,
                  "paused": false,
                  "control_version": 1,
                  "kind": "bank",
                  "kind_confirmed_at": null,
                  "last_attempt": null,
                  "last_success": 1795557000,
                  "last_error": null,
                  "components": {
                    "balances": {
                      "state": "ok",
                      "last_attempt": 1795556900,
                      "last_success": 1795557000,
                      "next_attempt": 0,
                      "retry_at": null,
                      "suspended": false,
                      "stale": false,
                      "age_seconds": null,
                      "stale_after_seconds": 600,
                      "last_error": null,
                      "failures": 0
                    },
                    "transactions": {
                      "state": "ok",
                      "last_attempt": 1795556900,
                      "last_success": 1795557000,
                      "next_attempt": 0,
                      "retry_at": null,
                      "suspended": false,
                      "stale": false,
                      "age_seconds": null,
                      "stale_after_seconds": 600,
                      "last_error": null,
                      "failures": 0
                    }
                  }
                }
              ]
            }
          ]
        }
        """
    }
}

private actor DelegatedPairingStub: DevicePairingAPI {
    enum Call: Equatable, Sendable {
        case exchange(actor: String?, priorToken: String?)
        case revoke(tokenID: String)
    }

    private(set) var calls: [Call] = []
    private var results: [Result<ExchangedDeviceToken, any Error>]
    private var holdNext = false
    private var gate: CheckedContinuation<Void, Never>?

    init(results: [Result<ExchangedDeviceToken, any Error>] = []) {
        self.results = results
    }

    var isHeld: Bool { gate != nil }

    func setResults(_ next: [Result<ExchangedDeviceToken, any Error>], holdNext: Bool = false) {
        results = next
        self.holdNext = holdNext
    }

    func release() {
        holdNext = false
        gate?.resume()
        gate = nil
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        calls.append(.exchange(actor: session.actor, priorToken: priorToken?.token))
        if holdNext {
            await withCheckedContinuation { continuation in
                gate = continuation
            }
        }
        guard !results.isEmpty else {
            throw DeviceExchangeError.http(status: 500, code: nil)
        }
        return try results.removeFirst().get()
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {
        calls.append(.revoke(tokenID: token.tokenID))
    }
}

private actor HeldBudgetStub: BudgetAPI {
    enum Outcome {
        case monthly(BudgetMonthly)
        case transactions(BudgetTransactionPage)
        case error(any Error)
    }

    private var hold = false
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var monthlyCalls = 0
    private(set) var transactionCursors: [String?] = []
    var monthlyOutcome: Outcome = .monthly(BudgetMonthly(
        period: "2026-11", currentMonth: "2026-11", currency: "PLN",
        availableCurrencies: ["PLN"], ledgerAsOf: Date(timeIntervalSince1970: 1_795_557_000),
        summary: BudgetSummary(startBudget: 2_000, spent: 400, remaining: 1_600),
        pace: nil, categories: []
    ))
    var pageOutcome: Outcome = .transactions(BudgetTransactionPage(
        transactions: [BudgetTransaction(
            id: "acc\u{1f}t1", accountID: "acc", entryReference: "t1",
            amount: 40, creditDebitIndicator: .dbit, currency: "PLN", bookingDate: "2026-11-15",
            payee: "Shop", details: nil, categoryID: nil, kind: "purchase", receipt: nil
        )],
        nextCursor: "cursor-page-2",
        filteredTotal: 2
    ))

    var isHeld: Bool { gate != nil }

    func armHold(_ armed: Bool = true) { hold = armed }

    func setMonthlyOutcome(_ outcome: Outcome) { monthlyOutcome = outcome }
    func setPageOutcome(_ outcome: Outcome) { pageOutcome = outcome }

    func release() {
        hold = false
        gate?.resume()
        gate = nil
    }

    private func waitIfHeld() async {
        guard hold else { return }
        await withCheckedContinuation { continuation in
            gate = continuation
        }
    }

    func monthlyBudget(period: String, currency: String?) async throws -> BudgetMonthly {
        monthlyCalls += 1
        await waitIfHeld()
        switch monthlyOutcome {
        case .monthly(let value): return value
        case .transactions: fatalError("unexpected outcome")
        case .error(let err): throw err
        }
    }

    func transactions(period: String, currency: String?, categoryID: String?, cursor: String?, limit: Int) async throws -> BudgetTransactionPage {
        transactionCursors.append(cursor)
        await waitIfHeld()
        switch pageOutcome {
        case .transactions(let page): return page
        case .monthly: fatalError("unexpected outcome")
        case .error(let err): throw err
        }
    }

    func status() async throws -> BudgetStatus {
        BudgetStatus(dataAsOf: Date(timeIntervalSince1970: 300))
    }

    func overview(period: String, currency: String?) async throws -> BudgetOverview {
        BudgetOverview(period: period, currencies: [], categories: [])
    }

    func categories() async throws -> [BudgetCategoryDefinition] { [] }

    func charts(period: String, currency: String?, history: Int) async throws -> BudgetChartSeries? { nil }

    func money() async throws -> BudgetMoney? { nil }
}

/// Returns the requested period and a fixed current month so next/previous can both load.
private actor EchoPeriodBudgetStub: BudgetAPI {
    private(set) var periods: [String] = []

    func monthlyBudget(period: String, currency: String?) async throws -> BudgetMonthly {
        periods.append(period)
        return BudgetMonthly(
            period: period, currentMonth: "2026-12", currency: currency ?? "PLN",
            availableCurrencies: ["PLN"], ledgerAsOf: Date(timeIntervalSince1970: 1_795_557_000),
            summary: BudgetSummary(startBudget: 100, spent: 10, remaining: 90),
            pace: nil, categories: []
        )
    }

    func transactions(period: String, currency: String?, categoryID: String?, cursor: String?, limit: Int) async throws -> BudgetTransactionPage {
        BudgetTransactionPage(transactions: [], nextCursor: nil, filteredTotal: 0)
    }

    func status() async throws -> BudgetStatus { BudgetStatus(dataAsOf: nil) }

    func overview(period: String, currency: String?) async throws -> BudgetOverview {
        BudgetOverview(period: period, currencies: [], categories: [])
    }

    func categories() async throws -> [BudgetCategoryDefinition] { [] }

    func charts(period: String, currency: String?, history: Int) async throws -> BudgetChartSeries? { nil }

    func money() async throws -> BudgetMoney? { nil }
}

/// Holds every in-flight budget read until `release`.
private actor GatedBudgetStub: BudgetAPI {
    private var hold = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var periods: [String] = []

    var isHeld: Bool { !waiters.isEmpty }

    func armHold() { hold = true }

    func release() {
        hold = false
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    private func waitIfHeld() async {
        guard hold else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func monthlyBudget(period: String, currency: String?) async throws -> BudgetMonthly {
        await waitIfHeld()
        periods.append(period)
        return BudgetMonthly(
            period: period, currentMonth: "2026-12", currency: currency ?? "PLN",
            availableCurrencies: ["PLN"], ledgerAsOf: Date(timeIntervalSince1970: 1_795_557_000),
            summary: BudgetSummary(startBudget: 100, spent: 10, remaining: 90),
            pace: nil, categories: []
        )
    }

    func transactions(period: String, currency: String?, categoryID: String?, cursor: String?, limit: Int) async throws -> BudgetTransactionPage {
        await waitIfHeld()
        return BudgetTransactionPage(transactions: [], nextCursor: nil, filteredTotal: 0)
    }

    func status() async throws -> BudgetStatus {
        await waitIfHeld()
        return BudgetStatus(dataAsOf: nil)
    }

    func overview(period: String, currency: String?) async throws -> BudgetOverview {
        await waitIfHeld()
        return BudgetOverview(period: period, currencies: [], categories: [])
    }

    func categories() async throws -> [BudgetCategoryDefinition] {
        await waitIfHeld()
        return []
    }

    func charts(period: String, currency: String?, history: Int) async throws -> BudgetChartSeries? {
        await waitIfHeld()
        return nil
    }

    func money() async throws -> BudgetMoney? {
        await waitIfHeld()
        return nil
    }
}

private final class DelegatedProbeTransport: ClientTransport, @unchecked Sendable {
    struct RequestRecord: Equatable, Sendable {
        let method: String
        let path: String?
        let operationID: String
        let contractVersion: String?
        let authorization: String?
    }

    private let lock = NSLock()
    private let responder: @Sendable (HTTPRequest, String) throws -> (Int, String?)
    private var recorded: [RequestRecord] = []

    init(_ responder: @escaping @Sendable (HTTPRequest, String) throws -> (Int, String?)) {
        self.responder = responder
    }

    var records: [RequestRecord] { lock.withLock { recorded } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        let version = request.headerFields[DelegatedFixture.contractHeader]
        let auth = request.headerFields[.authorization]
        lock.withLock {
            recorded.append(.init(method: request.method.rawValue, path: request.path, operationID: operationID,
                                  contractVersion: version, authorization: auth))
        }
        let (status, json) = try responder(request, operationID)
        var response = HTTPResponse(status: .init(code: status))
        guard let json else { return (response, nil) }
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(json))
    }
}

@MainActor
final class DelegatedBudgetTests: XCTestCase {
    private func makeSession(actor: String = "delegate") throws -> CredentialSessionStore {
        let suite = "vesta.delegated.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let urls = BackendURLStore(userDefaults: defaults)
        let store = CredentialSessionStore(backendURLStore: urls, keychain: TestSessionKeychain())
        try store.commitAuthoritative(origin: DelegatedFixture.origin, actor: actor, token: "v2.delegate.session")
        return store
    }

    func testCapabilityAbsentKeepsDelegateBlockedAndPre087BehaviorUnchanged() async throws {
        // Without delegated_budget or without 0.87.0 budget_delegated_read, delegate never sees Budget.
        XCTAssertNil(BudgetAccess.resolve(enabled: true, features: DelegatedFixture.baseFeatures, capabilities: DelegatedFixture.delegatedReadOnly))
        XCTAssertNil(BudgetAccess.resolve(enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: DelegatedFixture.receiptsOnly))
        let falseCanView = Capabilities(
            user: "delegate",
            delegatedReceipts: DelegatedFixture.receiptsOnly.delegatedReceipts,
            delegatedBudget: .init(permissions: [.budgetView], canView: false, canUseReceipts: true)
        )
        XCTAssertNil(BudgetAccess.resolve(enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: falseCanView))
        let missingPerm = Capabilities(
            user: "delegate",
            delegatedBudget: .init(permissions: [.budgetReceiptsMatch], canView: true, canUseReceipts: true)
        )
        XCTAssertNil(BudgetAccess.resolve(enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: missingPerm))

        // Owner with ownBudget + dual-target conflict fails closed.
        let ownerAccess = try XCTUnwrap(BudgetAccess.resolve(
            enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: DelegatedFixture.ownerBudget
        ))
        XCTAssertEqual(ownerAccess.role, .owner)
        XCTAssertTrue(ownerAccess.canEdit)
        XCTAssertFalse(ownerAccess.isDelegatedReadOnly)

        let dualGrant = Capabilities(
            user: "owner",
            ownBudget: DelegatedFixture.ownerBudget.ownBudget,
            delegatedBudget: DelegatedFixture.delegatedReadOnly.delegatedBudget
        )
        XCTAssertNil(BudgetAccess.resolve(enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: dualGrant))

        // Pre-0.87.0 MeCapabilities payload omitting delegated_budget key decodes cleanly with delegatedBudget == nil.
        let legacyCapabilitiesJSON = """
        {"user":"delegate","actor_tag":null,"installation_permissions":[],
         "own_budget":null,
         "delegated_receipts":{"permissions":["budget.receipts.add"],"can_use":true},
         "household_available":true}
        """
        let decodedLegacyCaps = try JSONDecoder().decode(MeCapabilitiesWire.self, from: Data(legacyCapabilitiesJSON.utf8)).capabilities
        XCTAssertNil(decodedLegacyCaps.delegatedBudget)
        XCTAssertNil(BudgetAccess.resolve(enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: decodedLegacyCaps))

        // End-to-end AppState for a receipts-only delegate when capability absent: receipts stay working, zero budget access.
        let session = try makeSession()
        let tokenStore = MemoryDeviceTokenStore(DelegatedFixture.delegatedToken(
            permissions: [.budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit],
            scope: .receipts
        ))
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.receiptsOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        XCTAssertEqual(app.phase, .ready)
        XCTAssertNil(app.budgetAccess)
        XCTAssertNil(app.budgetAPI)
        XCTAssertNil(app.makeBudgetStore())
        XCTAssertNotNil(app.receiptsAPI)
        XCTAssertNotNil(app.receiptReviewAPI)
    }

    func testPresentReadOnlyGrantsDelegateReadAccessAndDecodesStatusWithoutRequestLimits() async throws {
        let access = try XCTUnwrap(BudgetAccess.resolve(
            enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: DelegatedFixture.delegatedReadOnly
        ))
        XCTAssertEqual(access.role, .delegate)
        XCTAssertTrue(access.canView)
        XCTAssertFalse(access.canEdit)
        XCTAssertFalse(access.canUseReceipts)
        XCTAssertFalse(access.canMatchReceipts)
        XCTAssertTrue(access.isDelegatedReadOnly)

        let session = try makeSession()
        let tokenStore = MemoryDeviceTokenStore()
        let pairingAPI = DelegatedPairingStub(results: [.success(.init(
            credential: fakeDeviceToken,
            scope: .device,
            actor: "delegate",
            owner: "owner",
            ownerKey: DelegatedFixture.ownerKey,
            issuedPermissions: [Permission.budgetView.rawValue]
        ))])
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        let budgetStub = HeldBudgetStub()
        await mock.setBudgetStub(budgetStub)
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        XCTAssertEqual(app.budgetAccess, access)
        XCTAssertNotNil(app.budgetAPI)
        XCTAssertNil(app.receiptsAPI)
        XCTAssertNil(app.receiptReviewAPI)

        let pairingCalls = await pairingAPI.calls
        XCTAssertEqual(pairingCalls, [.exchange(actor: "delegate", priorToken: nil)])

        let store = try XCTUnwrap(app.makeBudgetStore())
        XCTAssertTrue(store.isDelegatedReadOnly)
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertNotNil(store.overview)
        XCTAssertEqual(store.transactions.count, 1)

        // Owner token on delegate ledger or vice versa must never authorize reads.
        XCTAssertFalse(NativeBudgetGate.allowsDevice(
            DelegatedFixture.delegatedToken(permissions: [.budgetView]),
            origin: DelegatedFixture.origin,
            actor: "delegate",
            access: BudgetAccess(role: .owner, canView: true, canEdit: true, canUseReceipts: false, canMatchReceipts: false, permissions: [.budgetView])
        ))
        XCTAssertTrue(NativeBudgetGate.allowsDevice(
            DelegatedFixture.delegatedToken(permissions: [.budgetView]),
            origin: DelegatedFixture.origin,
            actor: "delegate",
            access: access
        ))

        // Verify pinned 0.87.0 BudgetConnectionStatus decodes when request_limits is omitted on delegated status.
        let statusWire = try JSONDecoder().decode(
            Components.Schemas.BudgetStatus.self,
            from: Data(DelegatedFixture.statusWithoutRequestLimitsJSON().utf8)
        )
        XCTAssertNil(statusWire.status.first?.requestLimits)
        let mappedStatus = BudgetStatus(wire: statusWire)
        XCTAssertEqual(mappedStatus.dataAsOf, Date(timeIntervalSince1970: 1_795_557_000))
    }

    func testOmittedRequestLimitsDecodeAsNoSharedLimitState() throws {
        let statusWire = try JSONDecoder().decode(
            Components.Schemas.BudgetStatus.self,
            from: Data(DelegatedFixture.statusWithoutRequestLimitsJSON().utf8)
        )
        XCTAssertEqual(statusWire.status.count, 1)
        XCTAssertNil(statusWire.status.first?.requestLimits)
        XCTAssertEqual(
            BudgetStatus(wire: statusWire).dataAsOf,
            Date(timeIntervalSince1970: 1_795_557_000)
        )
    }

    func testDelegatedBudgetEditIsIgnored() throws {
        let contradictory = Capabilities(
            user: "delegate",
            delegatedBudget: .init(permissions: [.budgetView, .budgetEdit], canView: true, canUseReceipts: false)
        )
        let access = try XCTUnwrap(BudgetAccess.resolve(
            enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: contradictory
        ))
        XCTAssertEqual(access.role, .delegate)
        XCTAssertTrue(access.canView)
        XCTAssertFalse(access.canEdit)
        XCTAssertFalse(access.permissions.contains(.budgetEdit))
        XCTAssertEqual(access.permissions, [.budgetView])
        XCTAssertTrue(access.isDelegatedReadOnly)
    }

    func testPresentWithReceiptMatchAllowsDelegateReviewAndEvidenceWhileStayingReadOnlyForBudget() throws {
        let access = try XCTUnwrap(BudgetAccess.resolve(
            enabled: true, features: DelegatedFixture.fullFeatures, capabilities: DelegatedFixture.delegatedWithReceipts
        ))
        XCTAssertEqual(access.role, .delegate)
        XCTAssertTrue(access.canView)
        XCTAssertFalse(access.canEdit)
        XCTAssertTrue(access.canUseReceipts)
        XCTAssertTrue(access.canMatchReceipts)
        XCTAssertTrue(access.isDelegatedReadOnly)

        XCTAssertEqual(DelegatedFixture.delegatedWithReceipts.effectiveDeviceEligiblePermissions, [
            .budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch,
        ])

        let fullToken = DelegatedFixture.delegatedToken(permissions: [
            .budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch,
        ])
        XCTAssertTrue(ReceiptReviewGate.allowsDevice(
            fullToken, origin: DelegatedFixture.origin, actor: "delegate", capabilities: DelegatedFixture.delegatedWithReceipts
        ))
        XCTAssertTrue(ReceiptReviewGate.allowsMatching(fullToken, capabilities: DelegatedFixture.delegatedWithReceipts))
        XCTAssertTrue(ReceiptReviewGate.allowsTransactionSearch(
            fullToken, features: DelegatedFixture.fullFeatures, capabilities: DelegatedFixture.delegatedWithReceipts
        ))
        XCTAssertTrue(ReceiptReviewGate.allowsTransactionPickerV2(
            fullToken, features: DelegatedFixture.fullFeatures, capabilities: DelegatedFixture.delegatedWithReceipts
        ))
        XCTAssertTrue(ReceiptReviewGate.allowsEvidence(
            fullToken, features: DelegatedFixture.fullFeatures, capabilities: DelegatedFixture.delegatedWithReceipts
        ))
        XCTAssertTrue(ReceiptReviewGate.allowsGroupPayment(
            fullToken, features: DelegatedFixture.fullFeatures, capabilities: DelegatedFixture.delegatedWithReceipts
        ))
        // Pre-0.87.0 features must keep delegated group payment closed even if delegated_budget exists.
        XCTAssertFalse(ReceiptReviewGate.allowsGroupPayment(
            fullToken, features: DelegatedFixture.baseFeatures, capabilities: DelegatedFixture.delegatedWithReceipts
        ))
    }

    func testNarrowDelegatedTokenShowsPairAgainNoticeAndDoesNotExchange() async throws {
        let session = try makeSession()
        let narrow = DelegatedFixture.delegatedToken(
            permissions: [.budgetReceiptsAdd],
            scope: .receipts,
            tokenID: "narrow-token-id",
            tokenValue: "narrow-token-secret"
        )
        let tokenStore = MemoryDeviceTokenStore(narrow)
        let pairingAPI = DelegatedPairingStub()
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()
        await app.refresh()

        XCTAssertEqual(app.phase, .ready)
        XCTAssertEqual(app.budgetAccess?.role, .delegate)
        XCTAssertNil(app.budgetAPI)
        XCTAssertNil(app.receiptsAPI)
        XCTAssertEqual(app.budgetPairingNotice?.key, "To see the shared budget, unpair this device and then pair it again in Settings.")
        XCTAssertTrue(app.hasBoundDeviceForSettings)
        XCTAssertFalse(app.offersRotatingDevicePair)
        XCTAssertTrue(app.showsDevicePairingSettings)
        XCTAssertEqual(tokenStore.load()?.credential.tokenID, "narrow-token-id")
        let calls = await pairingAPI.calls
        XCTAssertEqual(calls, [])
    }

    func testBudgetOnlyDelegateCanPairAndUnpairTheBoundDevice() async throws {
        let session = try makeSession()
        let installed = DelegatedFixture.delegatedToken(permissions: [.budgetView])
        let tokenStore = MemoryDeviceTokenStore(installed)
        let replacement = ReceiptDeviceToken(token: "paired-again", tokenID: "paired-again-id", expiresAt: .string("e"))
        let pairingAPI = DelegatedPairingStub(results: [.success(.init(
            credential: replacement, scope: .device, actor: "delegate", owner: "owner",
            ownerKey: DelegatedFixture.ownerKey, issuedPermissions: [Permission.budgetView.rawValue]
        ))])
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        XCTAssertNil(app.receiptsAPI)
        XCTAssertEqual(app.budgetAccess?.role, .delegate)
        XCTAssertEqual(app.receiptPairing.status, .notPaired)
        XCTAssertTrue(app.hasBoundDeviceForSettings)
        XCTAssertTrue(app.offersRotatingDevicePair)
        var presentation = ReceiptPairingPresentation()
        presentation.present(in: app)
        XCTAssertTrue(presentation.isPresented(accessGeneration: app.receiptAccessGeneration))
        let callsBefore = await pairingAPI.calls
        XCTAssertEqual(callsBefore, [])

        let target = try XCTUnwrap(app.receiptUnpairTarget())
        try await app.unpairReceipts(target)
        XCTAssertNil(tokenStore.load())
        XCTAssertEqual(app.receiptPairing.status, .notPaired)
        XCTAssertFalse(app.hasBoundDeviceForSettings)
        presentation.present(in: app)
        XCTAssertTrue(presentation.isPresented(accessGeneration: app.receiptAccessGeneration))

        try await app.pairReceiptsByExchange()
        XCTAssertEqual(tokenStore.load()?.credential, replacement)
        XCTAssertEqual(app.receiptPairing.status, .notPaired)
        XCTAssertTrue(app.hasBoundDeviceForSettings)
        let calls = await pairingAPI.calls
        XCTAssertEqual(calls, [
            .revoke(tokenID: installed.credential.tokenID),
            .exchange(actor: "delegate", priorToken: nil),
        ])
    }

    func testBudgetPairingNoticeMatchesWhetherADeviceIsBound() async throws {
        let emptySession = try makeSession()
        let emptyPairing = ReceiptPairing(
            api: DelegatedPairingStub(), store: MemoryDeviceTokenStore(),
            serverURL: { DelegatedFixture.origin }
        )
        let emptyMock = MockHestiaAPI()
        await emptyMock.setFeatures(DelegatedFixture.delegatedFeatures)
        await emptyMock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let empty = AppState(
            api: emptyMock, receiptPairing: emptyPairing, sessionStore: emptySession,
            events: { _ in AsyncStream { $0.finish() } }
        )
        await empty.connect()
        XCTAssertEqual(empty.phase, .ready)
        XCTAssertNil(empty.budgetAPI)
        XCTAssertFalse(empty.hasBoundDeviceForSettings)
        XCTAssertEqual(empty.budgetPairingNotice?.key, "To see the shared budget, pair this device in Settings.")

        let boundSession = try makeSession()
        let narrow = DelegatedFixture.delegatedToken(
            permissions: [.budgetReceiptsAdd], scope: .device,
            tokenID: "narrow-token-id", tokenValue: "narrow-token-secret"
        )
        let boundPairing = ReceiptPairing(
            api: DelegatedPairingStub(), store: MemoryDeviceTokenStore(narrow),
            serverURL: { DelegatedFixture.origin }
        )
        let boundMock = MockHestiaAPI()
        await boundMock.setFeatures(DelegatedFixture.delegatedFeatures)
        await boundMock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let bound = AppState(
            api: boundMock, receiptPairing: boundPairing, sessionStore: boundSession,
            events: { _ in AsyncStream { $0.finish() } }
        )
        await bound.connect()
        XCTAssertTrue(bound.hasBoundDeviceForSettings)
        XCTAssertNil(bound.budgetAPI)
        XCTAssertEqual(
            bound.budgetPairingNotice?.key,
            "To see the shared budget, unpair this device and then pair it again in Settings."
        )
    }

    func testBudgetOnlyRotationReportsTheInstalledExchange() async throws {
        let session = try makeSession()
        let installed = DelegatedFixture.delegatedToken(
            permissions: [.budgetView], tokenID: "budget-token-id", tokenValue: "budget-token"
        )
        let replacement = ReceiptDeviceToken(token: "rotated-token", tokenID: installed.credential.tokenID, expiresAt: .string("e"))
        let tokenStore = MemoryDeviceTokenStore(installed)
        let pairingAPI = DelegatedPairingStub(results: [.success(.init(
            credential: replacement, scope: .device, actor: "delegate", owner: "owner",
            ownerKey: DelegatedFixture.ownerKey, issuedPermissions: [Permission.budgetView.rawValue]
        ))])
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        XCTAssertNotNil(app.budgetAPI)
        XCTAssertEqual(app.receiptPairing.status, .notPaired)
        XCTAssertTrue(app.offersRotatingDevicePair)
        let callsBefore = await pairingAPI.calls
        XCTAssertEqual(callsBefore, [])

        let installedExchange = try await app.pairReceiptsByExchange()
        XCTAssertTrue(installedExchange)
        XCTAssertEqual(tokenStore.load()?.credential, replacement)
        XCTAssertEqual(app.receiptPairing.status, .notPaired)
        XCTAssertNotNil(app.budgetAPI)
        let calls = await pairingAPI.calls
        XCTAssertEqual(calls, [.exchange(actor: "delegate", priorToken: installed.credential.token)])
    }

    func testHomeDoesNotOpenTheScannerWithoutAReceiptCredential() async throws {
        // Receipt use comes from the delegated budget grant. That grant is not this
        // token's receipt ledger, so connect must not rotate it into `budget.receipts.add`.
        let receiptAccess = Capabilities(
            user: "delegate",
            delegatedBudget: .init(
                permissions: [.budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit],
                canView: true, canUseReceipts: true
            ),
            householdAvailable: true
        )
        let session = try makeSession()
        let narrow = DelegatedFixture.delegatedToken(
            permissions: [.budgetView],
            tokenID: "budget-only-token",
            tokenValue: "budget-only-secret"
        )
        let pairingAPI = DelegatedPairingStub()
        let tokenStore = MemoryDeviceTokenStore(narrow)
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(receiptAccess)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        XCTAssertNotNil(app.receiptsAPI)
        XCTAssertTrue(app.hasBoundDeviceForSettings)
        XCTAssertEqual(tokenStore.load()?.credential.tokenID, "budget-only-token")
        XCTAssertEqual(app.receiptPairing.status, .notPaired)
        XCTAssertFalse(app.canCaptureReceipt)
        XCTAssertNil(app.receiptReviewAPI)
        let calls = await pairingAPI.calls
        XCTAssertEqual(calls, [])

        let capable = DelegatedFixture.delegatedToken(permissions: [
            .budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit,
        ], tokenID: "receipt-token", tokenValue: "receipt-secret")
        let capableAPI = DelegatedPairingStub()
        let capablePairing = ReceiptPairing(
            api: capableAPI, store: MemoryDeviceTokenStore(capable),
            serverURL: { DelegatedFixture.origin }
        )
        let capableMock = MockHestiaAPI()
        await capableMock.setFeatures(DelegatedFixture.delegatedFeatures)
        await capableMock.setCapabilities(receiptAccess)
        let capableApp = AppState(
            api: capableMock, receiptPairing: capablePairing,
            sessionStore: try makeSession(), events: { _ in AsyncStream { $0.finish() } }
        )
        await capableApp.connect()
        XCTAssertEqual(capableApp.receiptPairing.status, .paired)
        XCTAssertTrue(capableApp.canCaptureReceipt)
        XCTAssertNotNil(capableApp.receiptReviewAPI)
        let capableCalls = await capableAPI.calls
        XCTAssertEqual(capableCalls, [])
    }

    func testUnpairThenPairUnlocksDelegatedBudgetFromANarrowToken() async throws {
        let session = try makeSession()
        let narrow = DelegatedFixture.delegatedToken(
            permissions: [.budgetReceiptsAdd],
            scope: .device,
            tokenID: "narrow-token-id",
            tokenValue: "narrow-token-secret"
        )
        let replacement = ReceiptDeviceToken(token: "budget-token", tokenID: "budget-token-id", expiresAt: .string("e"))
        let tokenStore = MemoryDeviceTokenStore(narrow)
        let pairingAPI = DelegatedPairingStub(results: [.success(.init(
            credential: replacement, scope: .device, actor: "delegate", owner: "owner",
            ownerKey: DelegatedFixture.ownerKey, issuedPermissions: [Permission.budgetView.rawValue]
        ))])
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        XCTAssertNil(app.budgetAPI)
        XCTAssertNil(app.makeBudgetStore())
        XCTAssertTrue(app.hasBoundDeviceForSettings)
        XCTAssertFalse(app.offersRotatingDevicePair)
        XCTAssertEqual(
            app.budgetPairingNotice?.key,
            "To see the shared budget, unpair this device and then pair it again in Settings."
        )
        let callsBefore = await pairingAPI.calls
        XCTAssertEqual(callsBefore, [])

        let target = try XCTUnwrap(app.receiptUnpairTarget())
        try await app.unpairReceipts(target)
        XCTAssertNil(tokenStore.load())
        XCTAssertFalse(app.hasBoundDeviceForSettings)
        XCTAssertEqual(app.receiptPairingAction, .pair)

        try await app.pairReceiptsByExchange()
        let installed = try XCTUnwrap(tokenStore.load())
        XCTAssertEqual(installed.credential, replacement)
        XCTAssertEqual(installed.issuedPermissions, [Permission.budgetView.rawValue])
        XCTAssertNotNil(app.budgetAPI)
        XCTAssertNil(app.budgetPairingNotice)
        XCTAssertNotNil(app.makeBudgetStore())
        let calls = await pairingAPI.calls
        XCTAssertEqual(calls, [
            .revoke(tokenID: narrow.credential.tokenID),
            .exchange(actor: "delegate", priorToken: nil),
        ])
    }

    func testReadOnlyDelegateDeviceLimitShowsOwnerMessageInsteadOfSelfRemovalText() async throws {
        let session = try makeSession()
        let tokenStore = MemoryDeviceTokenStore()
        let pairingAPI = DelegatedPairingStub(results: [.failure(DeviceExchangeError.http(status: 409, code: "device_token_limit_reached"))])
        let pairing = ReceiptPairing(api: pairingAPI, store: tokenStore, serverURL: { DelegatedFixture.origin })
        pairing.bindSessionStore(session)
        pairing.setServerFeatures(DelegatedFixture.delegatedFeatures, capabilities: DelegatedFixture.delegatedReadOnly)

        let boundSession = try XCTUnwrap(session.currentSnapshot())
        do {
            try await pairing.exchange(
                session: boundSession,
                capabilities: DelegatedFixture.delegatedReadOnly,
                deviceName: "Test iPhone",
                nativeBudgetEnabled: true,
                receiptReviewEnabled: false,
                reason: .manual
            )
            XCTFail("Expected deviceLimit error")
        } catch DevicePairingError.deviceLimit {}

        XCTAssertEqual(pairing.deviceLimit?.isOwner, false)
        XCTAssertEqual(pairing.pairingNotice?.key, "hestia already has 5 paired devices. Ask the ledger owner to remove one.")
    }

    func testRevokedMidSessionClosesOnlyBudgetAndPreservesSessionAndReceipts() async throws {
        let session = try makeSession()
        let fullToken = DelegatedFixture.delegatedToken(permissions: [
            .budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch,
        ])
        let tokenStore = MemoryDeviceTokenStore(fullToken)
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        let budgetStub = HeldBudgetStub()
        await mock.setBudgetStub(budgetStub)
        await mock.setFeatures(DelegatedFixture.fullFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedWithReceipts)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        let store = try XCTUnwrap(app.makeBudgetStore())
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertNotNil(store.nextCursor)
        XCTAssertNotNil(app.receiptsAPI)
        XCTAssertNotNil(app.receiptReviewAPI)

        // Revoke budget.view while keeping receipt grants -> closes only Budget.
        await mock.setCapabilities(DelegatedFixture.receiptsOnly)
        await app.refresh()

        XCTAssertEqual(app.phase, .ready)
        XCTAssertNil(app.budgetAccess)
        XCTAssertNil(app.budgetAPI)
        XCTAssertNil(app.makeBudgetStore())
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.overview)
        XCTAssertNil(store.nextCursor)
        XCTAssertTrue(store.transactions.isEmpty)
        XCTAssertNotNil(app.receiptsAPI)
        XCTAssertNotNil(app.receiptReviewAPI)
        XCTAssertFalse(ReceiptReviewGate.allowsGroupPayment(
            fullToken, features: DelegatedFixture.fullFeatures, capabilities: DelegatedFixture.receiptsOnly
        ))
    }

    func testStaleBudgetResponsesAfterRevokeDropPayloadsAndDenialsUsingHeldContinuations() async throws {
        for lateOutcome in ["late-success", "late-403"] {
            let session = try makeSession()
            let token = DelegatedFixture.delegatedToken(permissions: [.budgetView])
            let tokenStore = MemoryDeviceTokenStore(token)
            let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: tokenStore, serverURL: { DelegatedFixture.origin })
            let mock = MockHestiaAPI()
            let budgetStub = HeldBudgetStub()
            await mock.setBudgetStub(budgetStub)
            await mock.setFeatures(DelegatedFixture.delegatedFeatures)
            await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
            let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
            await app.connect()

            let store = try XCTUnwrap(app.makeBudgetStore())
            await budgetStub.armHold(true)
            if lateOutcome == "late-403" {
                await budgetStub.setMonthlyOutcome(.error(BudgetError.forbidden))
            }
            let loadTask = Task { await store.load() }
            try await waitUntil("held budget load reaches server (\(lateOutcome))") {
                await budgetStub.isHeld
            }

            // Revoke delegated budget mid-flight while monthly read is suspended.
            await mock.setCapabilities(Capabilities(user: "delegate"))
            await app.refresh()

            XCTAssertNil(app.budgetAPI)
            XCTAssertTrue(store.isCleared)
            XCTAssertEqual(app.phase, .ready)

            // Release the held response after the grant was already revoked.
            await budgetStub.release()
            await loadTask.value

            XCTAssertTrue(store.isCleared, lateOutcome)
            XCTAssertNil(store.overview, lateOutcome)
            XCTAssertNil(store.failure, lateOutcome)
            XCTAssertEqual(app.phase, .ready, lateOutcome)
            XCTAssertEqual(app.budgetDenialHandlingCount, 0, lateOutcome)
            XCTAssertNil(app.notice, lateOutcome)
        }

        // Case 2: Held loadMore(cursor:) revoked mid-flight never appends late transactions or retains the cursor.
        let session = try makeSession()
        let token = DelegatedFixture.delegatedToken(permissions: [.budgetView])
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: MemoryDeviceTokenStore(token), serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        let budgetStub = HeldBudgetStub()
        await mock.setBudgetStub(budgetStub)
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedReadOnly)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        let store = try XCTUnwrap(app.makeBudgetStore())
        await store.load()
        XCTAssertEqual(store.nextCursor, "cursor-page-2")

        await budgetStub.armHold(true)
        await budgetStub.setPageOutcome(.transactions(BudgetTransactionPage(
            transactions: [BudgetTransaction(
                id: "acc\u{1f}t2", accountID: "acc", entryReference: "t2",
                amount: 99, creditDebitIndicator: .dbit, currency: "PLN", bookingDate: "2026-11-16",
                payee: "Late Shop", details: nil, categoryID: nil, kind: "purchase", receipt: nil
            )],
            nextCursor: "cursor-page-3",
            filteredTotal: 3
        )))
        let moreTask = Task { await store.loadMore() }
        try await waitUntil("held loadMore reaches server") { await budgetStub.isHeld }

        await mock.setCapabilities(Capabilities(user: "delegate"))
        await app.refresh()
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.nextCursor)

        await budgetStub.release()
        await moreTask.value

        XCTAssertTrue(store.isCleared)
        XCTAssertTrue(store.transactions.isEmpty)
        XCTAssertNil(store.nextCursor)
        XCTAssertEqual(app.phase, .ready)
    }

    func testOwnerBudgetSurvivesOptionalFeatureFlagDropAndRestore() async throws {
        let session = try makeSession(actor: "owner")
        let permissions: [Permission] = [
            .budgetView, .budgetEdit, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit, .budgetReceiptsMatch,
        ]
        let raw = permissions.map(\.rawValue)
        let token = StoredReceiptDeviceToken(
            server: DelegatedFixture.origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: DelegatedFixture.ownerKey, issuedPermissions: raw, lastUsableCeiling: raw,
            deviceScope: .device,
            credential: ReceiptDeviceToken(token: "owner-token", tokenID: "owner-token-id", expiresAt: .string("e"))
        )
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: MemoryDeviceTokenStore(token), serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        let budget = EchoPeriodBudgetStub()
        await mock.setBudgetStub(budget)
        let granted = DelegatedFixture.fullFeatures
        await mock.setFeatures(granted)
        await mock.setCapabilities(DelegatedFixture.ownerBudget)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        let now = try XCTUnwrap(BudgetStore.warsawCalendar.date(from: DateComponents(year: 2026, month: 11, day: 15)))
        let store = try XCTUnwrap(app.makeBudgetStore(now: now))
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.period, "2026-11")

        var dropped = granted
        dropped.receiptDeviceEvidence = false
        dropped.receiptDeviceGroupDetail = false
        dropped.budgetDelegatedRead = false
        await mock.setFeatures(dropped)
        await app.refresh()
        XCTAssertEqual(app.serverFeatures?.receiptDeviceGroupDetail, false)
        XCTAssertEqual(app.serverFeatures?.budgetDelegatedRead, false)
        XCTAssertNotNil(app.budgetAPI)
        XCTAssertFalse(store.isCleared)

        await store.nextMonth()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.period, "2026-12")
        XCTAssertNotNil(store.overview)
        XCTAssertFalse(store.isCleared)

        await mock.setFeatures(granted)
        await app.refresh()
        XCTAssertEqual(app.serverFeatures?.budgetDelegatedRead, true)
        XCTAssertNotNil(app.budgetAPI)
        await store.previousMonth()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.period, "2026-11")
        XCTAssertNotNil(store.overview)
        XCTAssertFalse(store.isCleared)
        let periods = await budget.periods
        XCTAssertEqual(periods, ["2026-11", "2026-12", "2026-11"])
    }

    private func ownerToken(ownerKey: String = DelegatedFixture.ownerKey,
                            tokenID: String = "owner-token-id",
                            tokenValue: String = "owner-token") -> StoredReceiptDeviceToken {
        let raw = [
            Permission.budgetView, .budgetEdit, .budgetReceiptsAdd, .budgetReceiptsView,
            .budgetReceiptsEdit, .budgetReceiptsMatch,
        ].map(\.rawValue)
        return StoredReceiptDeviceToken(
            server: DelegatedFixture.origin, provenance: .exchanged, actor: "owner", owner: "owner",
            ownerKey: ownerKey, issuedPermissions: raw, lastUsableCeiling: raw, deviceScope: .device,
            credential: ReceiptDeviceToken(token: tokenValue, tokenID: tokenID, expiresAt: .string("e"))
        )
    }

    private func openOwnerBudget() async throws -> (AppState, BudgetStore, GatedBudgetStub, MemoryDeviceTokenStore, MockHestiaAPI) {
        let session = try makeSession(actor: "owner")
        let tokenStore = MemoryDeviceTokenStore(ownerToken())
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: tokenStore, serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        let budget = GatedBudgetStub()
        await mock.setBudgetStub(budget)
        await mock.setFeatures(DelegatedFixture.fullFeatures)
        await mock.setCapabilities(DelegatedFixture.ownerBudget)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()
        let now = try XCTUnwrap(BudgetStore.warsawCalendar.date(from: DateComponents(year: 2026, month: 11, day: 15)))
        let store = try XCTUnwrap(app.makeBudgetStore(now: now))
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.period, "2026-11")
        return (app, store, budget, tokenStore, mock)
    }

    func testFenceChangeClosesBudgetIncludingAHeldRead() async throws {
        let viewOnly = Capabilities(
            user: "owner",
            ownBudget: .init(
                permissions: [.budgetView, .budgetReceiptsAdd, .budgetReceiptsView,
                              .budgetReceiptsEdit, .budgetReceiptsMatch],
                canView: true, canUseReceipts: true, canManageDevices: true
            ),
            householdAvailable: true
        )
        let withoutMatch = Capabilities(
            user: "owner",
            ownBudget: .init(
                permissions: [.budgetView, .budgetEdit, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit],
                canView: true, canUseReceipts: true, canManageDevices: true
            ),
            householdAvailable: true
        )
        for scenario in ["token-idle", "token-held", "access-idle", "match-held"] {
            let (app, store, budget, tokenStore, mock) = try await openOwnerBudget()
            let held = scenario.hasSuffix("held")
            let loading = Task { () -> Void in
                guard held else { return }
                await budget.armHold()
                await store.nextMonth()
            }
            if held {
                try await waitUntil("held next month (\(scenario))") { await budget.isHeld }
            }
            if scenario.hasPrefix("token") {
                try tokenStore.save(ownerToken(tokenID: "rotated-id", tokenValue: "rotated-token"))
            } else if scenario.hasPrefix("match") {
                await mock.setCapabilities(withoutMatch)
            } else {
                await mock.setCapabilities(viewOnly)
            }
            await app.refresh()
            if held {
                await budget.release()
                await loading.value
            } else {
                await loading.value
            }
            XCTAssertTrue(store.isCleared, scenario)
            XCTAssertFalse(store.isLoading, scenario)
            XCTAssertFalse(store.isLoadingMore, scenario)
            XCTAssertNil(store.overview, scenario)
            XCTAssertNil(store.nextCursor, scenario)
        }
    }

    func testOwnerKeyChangeClosesOpenBudget() async throws {
        let (app, store, _, tokenStore, _) = try await openOwnerBudget()
        try tokenStore.save(ownerToken(ownerKey: DelegatedFixture.altOwnerKey, tokenID: "other-ledger", tokenValue: "other-ledger-token"))
        await app.refresh()
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.overview)
        XCTAssertNotNil(app.budgetAPI)
    }

    func testSameSlotBearerRotationClosesOpenBudget() async throws {
        let (app, store, _, tokenStore, _) = try await openOwnerBudget()
        try tokenStore.save(ownerToken(tokenValue: "rotated-bearer"))
        await app.refresh()
        XCTAssertEqual(tokenStore.load()?.credential.tokenID, "owner-token-id")
        XCTAssertEqual(tokenStore.load()?.credential.token, "rotated-bearer")
        XCTAssertTrue(store.isCleared)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.overview)
    }

    func testFeatureRefreshDoesNotInterruptThermostatPowerOff() async throws {
        let session = try makeSession(actor: "owner")
        let tokenStore = MemoryDeviceTokenStore(ownerToken())
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: tokenStore, serverURL: { DelegatedFixture.origin })
        let capabilities = Capabilities(
            user: "owner", installation: [.iocView], ownBudget: DelegatedFixture.ownerBudget.ownBudget,
            householdAvailable: true
        )
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.fullFeatures)
        await mock.setCapabilities(capabilities)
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
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()
        XCTAssertEqual(app.phase, .ready)

        await mock.setHoldThermostat()
        let device = IdentifiedDevice(id: "9", device: .init(setpoint: nil, _switch: nil, _type: "thermostat"))
        let powerOff = Task { await app.setThermostatPower(device, on: false) }
        try await waitUntil("thermostat setpoint is held") { await mock.isThermostatHeld }

        var refreshed = DelegatedFixture.fullFeatures
        refreshed.receiptDeviceEvidence = false
        refreshed.receiptDeviceGroupDetail = false
        await mock.setFeatures(refreshed)
        await app.refresh()
        XCTAssertEqual(app.serverFeatures?.receiptDeviceEvidence, false)
        XCTAssertNotNil(app.budgetAPI)

        await mock.releaseThermostat()
        await powerOff.value
        let calls = await mock.calls
        let thermostat = calls.filter {
            switch $0 {
            case .setThermostat, .setThermostatPower: true
            default: false
            }
        }
        XCTAssertEqual(thermostat, [.setThermostat(9, 4), .setThermostatPower(9, false)])
    }

    func testDelegatedBudgetGrantDoesNotInterruptThermostatPowerOff() async throws {
        let session = try makeSession(actor: "owner")
        let tokenStore = MemoryDeviceTokenStore(ownerToken())
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: tokenStore, serverURL: { DelegatedFixture.origin })
        let capabilities = Capabilities(
            user: "owner", installation: [.iocView], ownBudget: DelegatedFixture.ownerBudget.ownBudget,
            householdAvailable: true
        )
        let mock = MockHestiaAPI()
        await mock.setFeatures(DelegatedFixture.fullFeatures)
        await mock.setCapabilities(capabilities)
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
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()
        XCTAssertEqual(app.phase, .ready)

        await mock.setHoldThermostat()
        let device = IdentifiedDevice(id: "9", device: .init(setpoint: nil, _switch: nil, _type: "thermostat"))
        let powerOff = Task { await app.setThermostatPower(device, on: false) }
        try await waitUntil("thermostat setpoint is held during a budget grant") { await mock.isThermostatHeld }

        let granted = Capabilities(
            user: capabilities.user, installation: capabilities.installation, ownBudget: capabilities.ownBudget,
            delegatedBudget: .init(permissions: [.budgetView, .budgetEdit], canView: true, canUseReceipts: false),
            householdAvailable: capabilities.householdAvailable
        )
        await mock.setCapabilities(granted)
        await app.refresh()
        XCTAssertEqual(app.capabilities?.delegatedBudget?.canView, true)
        XCTAssertNil(app.budgetAccess)

        await mock.releaseThermostat()
        await powerOff.value
        let calls = await mock.calls
        let thermostat = calls.filter {
            switch $0 {
            case .setThermostat, .setThermostatPower: true
            default: false
            }
        }
        XCTAssertEqual(thermostat, [.setThermostat(9, 4), .setThermostatPower(9, false)])
    }

    func testOlderServerAndFeatureRollbackFallbackDiscardsCursorsAndClosesOnlyBudget() async throws {
        // Case 1: Feature probe drops 0.87.0 (budget_delegated_read missing) or errors on 0.87.0.
        let transport = DelegatedProbeTransport { request, _ in
            guard request.path == "/api/auth/features" else { return (404, nil) }
            let version = request.headerFields[DelegatedFixture.contractHeader]
            if version == "0.87.0" || version == AlarmContract.memberAccessProbeVersion {
                return (200, #"{"auth_contract":2,"features":["capabilities","device_exchange","budget_native_read"],"qr_origin":null}"#)
            }
            return (200, """
            {"auth_contract":2,"features":["capabilities","device_exchange","budget_native_read"],"qr_origin":null,
             "receipt_device_transaction_search":true,"receipt_device_evidence":true}
            """)
        }
        let api = APIClient(transport: transport, budgetEnabled: { true }, receiptReviewEnabled: { false })
        let probed = try await api.probeFeatures(on: DelegatedFixture.origin)
        XCTAssertTrue(probed.supports(.budgetNativeRead))
        XCTAssertFalse(probed.budgetDelegatedRead)
        XCTAssertFalse(probed.supportsDelegatedBudget)
        XCTAssertEqual(probed.supportsAlarmMemberAccess, false)
        XCTAssertEqual(transport.records.compactMap(\.contractVersion), ["0.76.0", "0.87.0", "0.103.0"])

        // When 0.87.0 probe fails (500), base features survive cleanly without delegated budget.
        let failing087Transport = DelegatedProbeTransport { request, _ in
            guard request.path == "/api/auth/features" else { return (404, nil) }
            if request.headerFields[DelegatedFixture.contractHeader] == "0.87.0" { return (500, nil) }
            return (200, #"{"auth_contract":2,"features":["capabilities","device_exchange","budget_native_read"],"qr_origin":null}"#)
        }
        let fallbackFeatures = try await APIClient(
            transport: failing087Transport, budgetEnabled: { true }, receiptReviewEnabled: { false }
        ).probeFeatures(on: DelegatedFixture.origin)
        XCTAssertTrue(fallbackFeatures.supports(.budgetNativeRead))
        XCTAssertFalse(fallbackFeatures.budgetDelegatedRead)

        // Case 2: Mid-session rollback drops budget_delegated_read while BudgetStore holds a newer cursor.
        let session = try makeSession()
        let token = DelegatedFixture.delegatedToken(
            permissions: [.budgetView, .budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit]
        )
        let pairing = ReceiptPairing(api: DelegatedPairingStub(), store: MemoryDeviceTokenStore(token), serverURL: { DelegatedFixture.origin })
        let mock = MockHestiaAPI()
        await mock.setBudgetStub(HeldBudgetStub())
        await mock.setFeatures(DelegatedFixture.delegatedFeatures)
        await mock.setCapabilities(DelegatedFixture.delegatedWithReceipts)
        let app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { _ in AsyncStream { $0.finish() } })
        await app.connect()

        let store = try XCTUnwrap(app.makeBudgetStore())
        await store.load()
        XCTAssertNotNil(store.nextCursor)

        // Simulate rollback on /api/auth/features (even before capabilities catches up or when capabilities hits a transient error).
        await mock.setFeatures(DelegatedFixture.baseFeatures)
        await mock.setCapabilitiesError(.timedOut)
        await app.refresh()

        XCTAssertEqual(app.serverFeatures?.budgetDelegatedRead, false)
        XCTAssertNil(app.budgetAPI)
        XCTAssertNil(app.makeBudgetStore())
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.nextCursor)
        XCTAssertEqual(app.phase, .ready)
        XCTAssertNotNil(app.receiptsAPI)
    }

    func testBearerMiddlewareSets0870OnlyOnNegotiatedEndpoints() async throws {
        let sessionStore = try makeSession()
        let session = sessionStore.currentSnapshot()
        let pairing = ReceiptPairing(
            store: MemoryDeviceTokenStore(DelegatedFixture.delegatedToken(
                permissions: [.budgetView, .budgetReceiptsAdd]
            )),
            serverURL: { DelegatedFixture.origin }
        )
        pairing.bindSessionStore(sessionStore)
        pairing.setServerFeatures(DelegatedFixture.delegatedFeatures, capabilities: DelegatedFixture.delegatedWithReceipts)

        let transport = DelegatedProbeTransport { _, operationID in
            if operationID == Operations.ExchangeNativeSession.id {
                return (200, """
                {"token":"t","token_id":"id","scope":"device","actor":"delegate","owner":"owner",
                 "owner_key":"\(DelegatedFixture.ownerKey)","issued_permissions":["budget.view"],"expires_at":"2027-01-01T00:00:00Z"}
                """)
            }
            return (200, "{}")
        }
        let middleware = BearerAuthMiddleware(
            session: session, receiptPairing: pairing, budgetEnabled: { true }, receiptReviewEnabled: { true }
        )

        let cases: [(operation: String, path: String, expectedVersion: String?)] = [
            (Operations.MeCapabilities.id, "/api/me/capabilities", "0.87.0"),
            (Operations.ExchangeNativeSession.id, "/api/auth/device-token", "0.87.0"),
            (Operations.GetBudgetAnalyticsTransactions.id, "/api/budget/analytics/transactions", "0.60.0"),
            (Operations.GetBudgetStatus.id, "/api/budget/status", nil),
            (Operations.GetBudgetAnalyticsMonthlyBudget.id, "/api/budget/analytics/monthly-budget", "0.111.0"),
            (Operations.Whoami.id, "/api/whoami", nil),
            (Operations.ParseBudgetReceiptText.id, "/api/budget/receipts/parse-text", nil),
        ]

        for (operation, path, _) in cases {
            let method: HTTPRequest.Method = (operation == Operations.ExchangeNativeSession.id || operation == Operations.ParseBudgetReceiptText.id) ? .post : .get
            let request = HTTPRequest(method: method, scheme: DelegatedFixture.origin.scheme, authority: DelegatedFixture.origin.host, path: path)
            _ = try await middleware.intercept(request, body: nil, baseURL: DelegatedFixture.origin, operationID: operation) { req, body, url in
                try await transport.send(req, body: body, baseURL: url, operationID: operation)
            }
        }

        let got = Dictionary(uniqueKeysWithValues: transport.records.map { ($0.operationID, $0.contractVersion) })
        for (operation, _, expectedVersion) in cases {
            XCTAssertEqual(got[operation] ?? nil, expectedVersion, operation)
        }
    }

    func testUnknownFutureEnumsAndPermissionsDegradeSafelyInsteadOfFailing() throws {
        // 1. Future AuthDeviceTokenResult.scope value decodes to .unknown and is denied for budget reads.
        let futureTokenJSON = """
        {"token":"new-tok","token_id":"new-id","scope":"future_scope","actor":"delegate",
         "owner":"owner","owner_key":"\(DelegatedFixture.ownerKey)",
         "issued_permissions":["budget.view"],"expires_at":"2027-01-01T00:00:00Z"}
        """
        let tokenWire = try JSONDecoder().decode(AuthDeviceTokenResultWire.self, from: Data(futureTokenJSON.utf8))
        XCTAssertEqual(tokenWire.scope, .unknown)
        let unknownScopeToken = StoredReceiptDeviceToken(
            server: DelegatedFixture.origin, provenance: .exchanged, actor: "delegate", owner: "owner",
            ownerKey: DelegatedFixture.ownerKey, issuedPermissions: [Permission.budgetView.rawValue],
            lastUsableCeiling: [Permission.budgetView.rawValue], deviceScope: tokenWire.scope,
            credential: ReceiptDeviceToken(token: tokenWire.token, tokenID: tokenWire.tokenId, expiresAt: .string(tokenWire.expiresAt))
        )
        XCTAssertFalse(NativeBudgetGate.allowsDevice(
            unknownScopeToken, origin: DelegatedFixture.origin, actor: "delegate",
            access: BudgetAccess.resolve(enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: DelegatedFixture.delegatedReadOnly)
        ))

        // 2. Unknown permission strings in delegated_budget degrade gracefully without failing decoding.
        let capabilitiesJSON = """
        {"user":"delegate","actor_tag":null,"installation_permissions":["future.perm"],
         "own_budget":null,
         "delegated_receipts":{"permissions":[],"can_use":false},
         "delegated_budget":{"permissions":["budget.view","budget.future.admin"],"can_view":true,"can_use_receipts":false},
         "household_available":true}
        """
        let capabilities = try JSONDecoder().decode(MeCapabilitiesWire.self, from: Data(capabilitiesJSON.utf8)).capabilities
        let access = try XCTUnwrap(BudgetAccess.resolve(
            enabled: true, features: DelegatedFixture.delegatedFeatures, capabilities: capabilities
        ))
        XCTAssertEqual(access.permissions, [.budgetView])
        XCTAssertFalse(access.canEdit)
        XCTAssertTrue(access.isDelegatedReadOnly)

        // 3. Unknown future feature flags in AuthFeatures degrade safely.
        let authFeaturesJSON = """
        {"auth_contract":2,"features":["capabilities","device_exchange","budget_native_read","future_feature"],
         "qr_origin":null,"budget_delegated_read":true}
        """
        let decodedFeatures = try JSONDecoder().decode(Components.Schemas.AuthFeatures.self, from: Data(authFeaturesJSON.utf8))
        let mappedFeatures = decodedFeatures.serverFeatures(qrOrigin: nil, contractVersion: "0.87.0")
        XCTAssertTrue(mappedFeatures.budgetDelegatedRead)
        XCTAssertTrue(mappedFeatures.supportsDelegatedBudget)
    }
}
