import XCTest
import Foundation
import HTTPTypes
import OpenAPIRuntime
@testable import Vesta

private enum ReviewFixtures {
    static let origin = URL(string: "https://hestia.example")!
    static let ownerKey = String(repeating: "b", count: 43)
    static let ids = [
        "00000000-0000-0000-0000-000000000001",
        "00000000-0000-0000-0000-000000000002",
        "00000000-0000-0000-0000-000000000003",
        "00000000-0000-0000-0000-000000000004",
    ]
    static let linkedTransaction = BudgetReceiptLinkedTransactionWire(
        accountLabel: "Test account", bookingDate: "2026-11-23", amount: "-12.34", currency: "PLN"
    )

    static func summary(_ index: Int = 0, shop: String? = "Shop", chain: String? = nil, version: Int = 1) -> ReceiptReviewSummary {
        .init(receiptId: ids[index], rawShopName: shop, chainKey: chain, version: version)
    }

    static func detail(_ index: Int = 0, shop: String? = "Shop", version: Int = 1) -> ReceiptDetail {
        .init(summary: summary(index, shop: shop, version: version), lines: [.init()])
    }

    static func candidate(_ index: Int = 0, strength: ReceiptCandidate.MatchStrengthPayload = .nip) -> ReceiptCandidate {
        .init(accountId: "account", entryReference: "entry-\(index)", matchStrength: strength,
              candidateToken: "candidate-\(index)")
    }

    static func capabilities(matching: Bool = true) -> Capabilities {
        var permissions = ReceiptReviewGate.requiredPermissions
        if matching { permissions.insert(.budgetReceiptsMatch) }
        return Capabilities(user: "u", ownBudget: .init(
            permissions: permissions, canView: false, canUseReceipts: true, canManageDevices: true
        ))
    }

    static func device(matching: Bool = true, provenance: DeviceTokenProvenance = .exchanged,
                       owner: String = "u") -> StoredReceiptDeviceToken {
        var permissions = ReceiptReviewGate.requiredPermissions
        if matching { permissions.insert(.budgetReceiptsMatch) }
        return .init(server: origin, provenance: provenance, actor: "u", owner: owner, ownerKey: ownerKey,
                     issuedPermissions: permissions.map(\.rawValue), lastUsableCeiling: permissions.map(\.rawValue),
                     deviceScope: .device, credential: fakeDeviceToken)
    }

    static var features: ServerFeatures {
        .init(authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil, isLegacy: false)
    }

    static var scope: ReceiptSessionScope {
        .init(origin: origin, actor: "u", ownerKey: ownerKey, credential: fakeDeviceToken)
    }

    static func candidateObject(strength: String = "nip") -> [String: Any] {
        [
            "account_id": "account", "entry_reference": "entry-0", "amount": "12.34", "currency": "PLN",
            "credit_debit_indicator": "DBIT", "transaction_date": "2026-11-22", "booking_date": NSNull(),
            "value_date": NSNull(), "merchant_token_hit": true, "match_strength": strength,
            "date_distance": 0, "candidate_token": "candidate-0",
        ]
    }

    static func summaryObject(_ index: Int = 0, hints: Bool = false) -> [String: Any] {
        var object: [String: Any] = [
            "receipt_id": ids[index], "shop_id": NSNull(), "chain_key": NSNull(), "raw_shop_name": "Shop",
            "raw_nip": NSNull(), "receipt_kind": "purchase", "receipt_date": "2026-11-22", "receipt_time": NSNull(),
            "total_amount": "12.34", "currency": "PLN", "payment_method": "card", "status": "imported",
            "source_kind": "email", "linked": false, "linked_account_id": NSNull(), "linked_entry_ref": NSNull(),
            "version": 1, "created_at": 0, "updated_at": 0, "image_available": false,
            "image_expires_at": NSNull(), "raw_text_expires_at": NSNull(), "math_delta": NSNull(),
        ]
        if hints {
            object["gateway_status"] = "registered"
            object["payee_host"] = "hestia.example"
            object["has_document"] = false
        }
        return object
    }

    static func detailObject(_ index: Int = 0, hints: Bool = false) -> [String: Any] {
        var object = summaryObject(index, hints: hints)
        object["lines"] = [[
            "line_no": 1, "line_kind": "item", "raw_name": "Item", "raw_name_key": "item",
            "ptu_code": NSNull(), "quantity": "1", "raw_unit": NSNull(), "unit_price_raw": "12.34",
            "gross_line_total": "12.34", "discount_amount": "0", "net_line_total": "12.34",
        ]]
        return object
    }

    static func data(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}

private actor ReviewResponseGate {
    private(set) var isWaiting = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            if released { continuation.resume() }
            else {
                isWaiting = true
                self.continuation = continuation
            }
        }
    }

    func release() {
        released = true
        isWaiting = false
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private func waitForHeldGroupResponse(_ gate: ReviewResponseGate, pending: Task<Void, Never>) async throws {
    do {
        try await waitUntil("the receipt group response is held") { await gate.isWaiting }
    } catch {
        pending.cancel()
        await gate.release()
        await pending.value
        throw error
    }
}

private actor MockReceiptReviewAPI: ReceiptReviewAPI {
    enum Call: Equatable {
        case list(String?)
        case detail(String)
        case confirm(String, Int, String?)
        case evidenceDetail(String)
        case attachEvidence
        case groupDetail(String)
    }

    private(set) var calls: [Call] = []
    private(set) var confirms: [ReceiptConfirmRequest] = []
    private(set) var transactionSearches: [Components.Schemas.BudgetReceiptTransactionSearchRequest] = []
    private var pages: [String: ReceiptReviewPage] = [:]
    private var details: [String: Result<ReceiptDetailResult, ReceiptError>] = [:]
    private var evidenceDetail: ReceiptDetailResult?
    private var evidenceError: ReceiptError?
    /// Stands in for the API boundary, which records a 0.74 429 in the paired device's cooldown.
    private var evidenceRateLimitPairing: ReceiptPairing?
    private var evidenceRateLimitCommitID: UUID?
    private var groupDetail: Result<ReceiptDeviceGroupDetail, ReceiptError> = .failure(.notFound)
    private var groupGate: ReviewResponseGate?
    /// Stands in for the API boundary, which records a 429 in the paired device's group cooldown.
    private var groupRateLimitCooldown: ReceiptDetailCooldown?
    private var groupRateLimitCommitID: UUID?
    private var transactionPages: [String: Result<Components.Schemas.BudgetReceiptTransactionSearchResult, ReceiptError>] = [:]
    private var confirmErrors: [String: ReceiptError] = [:]
    private var detailGates: [String: ReviewResponseGate] = [:]
    private var confirmGates: [String: ReviewResponseGate] = [:]
    private var transactionSearchGates: [String: ReviewResponseGate] = [:]
    private var supportsMultiStatus = true
    private(set) var listFilters: [ReceiptReviewListFilter] = []

    func setPage(cursor: String?, receipts: [ReceiptReviewSummary], next: String?) {
        pages[cursor ?? "first"] = .init(
            receipts: receipts, nextCursor: next.map { ReceiptReviewCursor(value: $0, filter: .needsAction) }
        )
    }

    func setDetail(_ receipt: ReceiptDetail, candidates: [ReceiptCandidate]? = nil) {
        details[receipt.summary.receiptId] = .success(.init(receipt: receipt, candidates: candidates))
    }

    func setEvidenceDetail(_ detail: ReceiptDetailResult) { evidenceDetail = detail }
    func setEvidenceError(_ error: ReceiptError?, recordingIn pairing: ReceiptPairing? = nil, sessionCommitID: UUID? = nil) {
        evidenceError = error
        evidenceRateLimitPairing = pairing
        evidenceRateLimitCommitID = sessionCommitID
    }
    func setGroupDetail(
        _ detail: Result<ReceiptDeviceGroupDetail, ReceiptError>, gate: ReviewResponseGate? = nil,
        recordingIn cooldown: ReceiptDetailCooldown? = nil, sessionCommitID: UUID? = nil
    ) {
        groupDetail = detail
        groupGate = gate
        groupRateLimitCooldown = cooldown
        groupRateLimitCommitID = sessionCommitID
    }

    func setTransactionPage(
        _ result: Result<Components.Schemas.BudgetReceiptTransactionSearchResult, ReceiptError>, cursor: String? = nil
    ) {
        transactionPages[cursor ?? "first"] = result
    }

    func setDetailError(_ id: String, _ error: ReceiptError) { details[id] = .failure(error) }
    func setConfirmError(_ id: String, _ error: ReceiptError?) { confirmErrors[id] = error }
    func holdDetail(_ id: String, gate: ReviewResponseGate) { detailGates[id] = gate }
    func holdConfirm(_ id: String, gate: ReviewResponseGate) { confirmGates[id] = gate }
    func holdTransactionSearch(_ id: String, gate: ReviewResponseGate) { transactionSearchGates[id] = gate }
    func rejectMultiStatusLists() { supportsMultiStatus = false }

    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        calls.append(.list(cursor?.value))
        let filter = cursor?.filter ?? firstPageFilter
        listFilters.append(filter)
        if filter == .needsAction && !supportsMultiStatus { throw ReceiptError.unsupportedContractVersion }
        return pages[cursor?.value ?? "first"] ?? .init(receipts: [])
    }

    func receiptDetail(
        id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetailResult {
        calls.append(.detail(id))
        if let gate = detailGates[id] { await gate.wait() }
        if let result = details[id] { return try result.get() }
        let components = id.split(separator: "-")
        let index = components.last.flatMap { Int($0) }.map { max(0, $0 - 1) } ?? 0
        return .init(receipt: ReviewFixtures.detail(index), candidates: nil)
    }

    func receiptDetailForEvidence(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDetailResult {
        calls.append(.evidenceDetail(id))
        if let evidenceError {
            if case .rateLimited(let retryAfter) = evidenceError {
                await evidenceRateLimitPairing?.recordEvidenceDetailRateLimit(
                    retryAfter, for: scope, sessionCommitID: evidenceRateLimitCommitID
                )
            }
            throw evidenceError
        }
        guard let evidenceDetail else { throw ReceiptError.notFound }
        return evidenceDetail
    }

    func receiptGroupDetail(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail {
        calls.append(.groupDetail(id))
        let detail = groupDetail
        if case .failure(.rateLimited(let retryAfter)) = detail, let groupRateLimitCooldown {
            await groupRateLimitCooldown.record(retryAfter, for: scope, sessionCommitID: groupRateLimitCommitID)
        }
        if let groupGate { await groupGate.wait() }
        return try detail.get()
    }

    func attachReceiptEvidence(
        _ request: ReceiptEvidenceRequest, scope: ReceiptSessionScope
    ) async throws -> ReceiptDetail {
        calls.append(.attachEvidence)
        throw ReceiptError.forbidden
    }

    func searchReceiptTransactions(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope: ReceiptSessionScope
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult {
        transactionSearches.append(request)
        let response = transactionPages[request.cursor ?? "first", default: .success(.init(items: []))]
        if let gate = transactionSearchGates.removeValue(forKey: request.receiptId) { await gate.wait() }
        return try response.get()
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        calls.append(.confirm(request.receiptId, request.expectedVersion, request.link?.entryReference))
        confirms.append(request)
        if let gate = confirmGates[request.receiptId] { await gate.wait() }
        if let error = confirmErrors[request.receiptId] { throw error }
        let index = ReviewFixtures.ids.firstIndex(of: request.receiptId) ?? 0
        var detail = ReviewFixtures.detail(index, version: request.expectedVersion + 1)
        detail.summary.status = .confirmed
        if request.link?.transactionId != nil { detail.summary.linked = true }
        return detail
    }
}

final class ReceiptReviewMappingTests: XCTestCase {
    func testOptionalGroupMarkerDoesNotBreakLegacyReceiptDetail() throws {
        var fixture = ReviewFixtures.detailObject()
        for marker in [NSNull(), ["group_id": "invalid"]] as [Any] {
            fixture["link_group"] = marker
            let detail = try JSONDecoder().decode(ReceiptDetail.self, from: ReviewFixtures.data(fixture))
            XCTAssertNil(detail.summary.linkGroup)
        }
        fixture["link_group"] = [
            "group_id": ReceiptDeviceGroupFixture.id, "group_version": 3, "member_count": 2,
        ]
        let detail = try JSONDecoder().decode(ReceiptDetail.self, from: ReviewFixtures.data(fixture))
        XCTAssertEqual(detail.summary.linkGroup, ReceiptDeviceGroupFixture.reference)
    }

    func testStaleCandidateHasReviewSpecificRecoveryCopy() {
        let error = ReceiptError.from(status: 409, code: "budget_receipt_stale_source")
        XCTAssertEqual(error.reviewMessage.key, "This match changed. Open the receipt again to choose a transaction.")
        XCTAssertEqual(error.message.key, "Pick a different transaction or save the receipt without one.")

        let suspected = ReceiptError.linkMayBeRefused
        XCTAssertEqual(suspected.title.key, "Receipt rejected")
        XCTAssertEqual(
            suspected.message.key,
            "The server may have refused the bank transaction, for example because the date was edited. Check the date, or choose “Don’t link” and save again."
        )
        XCTAssertEqual(suspected.reviewCode, "budget_receipt_invalid_request")
        XCTAssertEqual(suspected.evidenceReviewMessage.key, "This receipt could not be attached as payment evidence.")
    }

    func testDisplayShopNameInListAndDetailWhenPresentBlankNullOrAbsent() throws {
        let names: [(Any?, String)] = [("Issuer", "Issuer"), ("", "Shop"), (" \t\n", "Shop"), (NSNull(), "Shop"), (nil, "Shop")]
        for (name, expected) in names {
            var summaryObject = ReviewFixtures.summaryObject()
            var detailObject = ReviewFixtures.detailObject()
            summaryObject["display_shop_name"] = name
            detailObject["display_shop_name"] = name

            let summary = try JSONDecoder().decode(ReceiptReviewSummary.self, from: ReviewFixtures.data(summaryObject))
            let detail = try JSONDecoder().decode(ReceiptDetail.self, from: ReviewFixtures.data(detailObject))
            XCTAssertEqual(summary.displayShopName, name as? String)
            XCTAssertEqual(detail.summary.displayShopName, name as? String)
            XCTAssertEqual(summary.shopNameForDisplay, expected)
            XCTAssertEqual(detail.summary.shopNameForDisplay, expected)
            XCTAssertEqual(ReceiptMerchantGroup.group([summary]).first?.name, expected)
            XCTAssertEqual(detail.summary.rawShopName, "Shop")
        }
    }

    func testOptionalHintsMayBeAbsentOrPresent() throws {
        let absent = try JSONDecoder().decode(
            ReceiptReviewSummary.self, from: ReviewFixtures.data(ReviewFixtures.summaryObject())
        )
        XCTAssertNil(absent.gatewayStatus)
        XCTAssertNil(absent.payeeHost)
        XCTAssertNil(absent.hasDocument)

        let present = try JSONDecoder().decode(
            ReceiptDetail.self, from: ReviewFixtures.data(ReviewFixtures.detailObject(hints: true))
        )
        XCTAssertEqual(present.summary.gatewayStatus, .registered)
        XCTAssertEqual(present.summary.payeeHost, "hestia.example")
        XCTAssertEqual(present.summary.hasDocument, false)
        let encoded = try JSONEncoder().encode(present)
        XCTAssertEqual(try JSONDecoder().decode(ReceiptDetail.self, from: encoded), present)
    }

    func testRequiredNullableKeysRejectMissingAndAcceptNull() throws {
        var summary = ReviewFixtures.summaryObject()
        summary.removeValue(forKey: "raw_nip")
        XCTAssertThrowsError(try JSONDecoder().decode(
            ReceiptReviewSummary.self, from: ReviewFixtures.data(summary)
        ))

        var list = try XCTUnwrap(JSONSerialization.jsonObject(with: ReviewFixtures.data([
            "receipts": [ReviewFixtures.summaryObject()], "next_cursor": NSNull(),
        ])) as? [String: Any])
        list.removeValue(forKey: "next_cursor")
        XCTAssertThrowsError(try JSONDecoder().decode(ReceiptListPage.self, from: ReviewFixtures.data(list)))
    }

    func testLegacyScanMayOmitNullableFieldsAndCandidateStrength() throws {
        var detail = ReviewFixtures.detailObject()
        detail["status"] = "draft"
        detail["source_kind"] = "live_text"
        detail.removeValue(forKey: "linked_entry_ref")
        var lines = try XCTUnwrap(detail["lines"] as? [[String: Any]])
        lines[0].removeValue(forKey: "raw_unit")
        detail["lines"] = lines
        var candidate = ReviewFixtures.candidateObject()
        candidate.removeValue(forKey: "transaction_date")
        candidate.removeValue(forKey: "match_strength")
        let result = try JSONDecoder().decode(ReceiptParseResult.self, from: ReviewFixtures.data([
            "receipt_id": ReviewFixtures.ids[0], "version": 1,
            "draft": detail, "candidates": [candidate], "warnings": [],
        ]))
        XCTAssertNil(result.draft.summary.linkedEntryRef)
        XCTAssertNil(result.draft.lines.first?.rawUnit)
        XCTAssertEqual(result.candidates.first?.matchStrength, ReceiptCandidate.MatchStrengthPayload.none)
    }

    func testPreselectsOnlyExactlyOneStrongCandidate() {
        for strength in [ReceiptCandidate.MatchStrengthPayload.id, .nip, .distinctive] {
            let candidate = ReviewFixtures.candidate(strength: strength)
            XCTAssertEqual(ReceiptReviewStore.preselectedCandidate(from: [candidate]), candidate)
        }
        for strength in [ReceiptCandidate.MatchStrengthPayload.generic, .none, .unknown] {
            XCTAssertNil(ReceiptReviewStore.preselectedCandidate(from: [ReviewFixtures.candidate(strength: strength)]))
        }
        XCTAssertNil(ReceiptReviewStore.preselectedCandidate(from: []))
        XCTAssertNil(ReceiptReviewStore.preselectedCandidate(from: [
            ReviewFixtures.candidate(0, strength: .id), ReviewFixtures.candidate(1, strength: .distinctive),
        ]))
    }
}

@MainActor
private final class ReceiptGroupTestAccess {
    var allowsGroup = false
    var allowsPayment = false
    var accessDenied = false
    var budgetSwitched = false
}

@MainActor
final class ReceiptReviewStoreTests: XCTestCase {
    func testReceiptGroupDenialAndFeatureWithdrawalKeepOrdinaryDetail() async throws {
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        let access = ReceiptGroupTestAccess()
        let review = SessionBoundReceiptReviewAPI(
            api: api, scope: ReviewFixtures.scope, isCurrent: { true },
            onDenial: { _ in
                access.accessDenied = true
                return true
            }, allowsGroupDetail: { access.allowsGroup }
        )
        let store = ReceiptReviewStore(api: review, scope: ReviewFixtures.scope, allowsGroupDetail: { access.allowsGroup })
        await store.load()
        await store.select(receipt.summary)
        XCTAssertFalse(store.canOpenReceiptGroup)
        await store.loadReceiptGroup()
        let ordinaryCalls = await api.calls
        XCTAssertEqual(ordinaryCalls, [.list(nil), .detail(receipt.summary.receiptId)])
        access.allowsGroup = true
        let failures: [(ReceiptError, ReceiptGroupFailure)] = [(.forbidden, .noAccess), (.notFound, .empty)]
        for (error, expected) in failures {
            await api.setGroupDetail(.failure(error))
            XCTAssertTrue(store.canOpenReceiptGroup)
            await store.loadReceiptGroup()
            XCTAssertNil(store.receiptGroup)
            XCTAssertEqual(store.receiptGroupFailure, expected)
            XCTAssertNil(store.failure)
            XCTAssertFalse(store.isDenied)
            XCTAssertEqual(store.detail?.summary, receipt.summary)
        }
        XCTAssertFalse(access.accessDenied)
        let gate = ReviewResponseGate()
        await api.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()), gate: gate)
        let pending = Task { await store.loadReceiptGroup() }
        try await waitForHeldGroupResponse(gate, pending: pending)
        XCTAssertTrue(store.isLoadingReceiptGroup)
        await store.loadReceiptGroup()
        let groupCalls = await api.calls.filter { $0 == .groupDetail(ReceiptDeviceGroupFixture.id) }
        XCTAssertEqual(groupCalls.count, 3)
        access.allowsGroup = false
        store.updateMatchAccess()
        await gate.release()
        await pending.value
        XCTAssertNil(store.receiptGroup)
        XCTAssertFalse(store.isLoadingReceiptGroup)
        XCTAssertEqual(store.detail?.summary, receipt.summary)
    }

    func testDismissedGroupIgnoresLate401AndOpenGroupHandles401() async throws {
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        let access = ReceiptGroupTestAccess()
        let review = SessionBoundReceiptReviewAPI(
            api: api, scope: ReviewFixtures.scope, isCurrent: { true },
            onDenial: { _ in
                access.accessDenied = true
                return true
            }, allowsGroupDetail: { true }
        )
        let store = ReceiptReviewStore(api: review, scope: ReviewFixtures.scope, allowsGroupDetail: { true })
        await store.load()
        await store.select(receipt.summary)
        let gate = ReviewResponseGate()
        let unauthorized = ReceiptError.api(.unauthorized)
        await api.setGroupDetail(.failure(unauthorized), gate: gate)
        let pending = Task { await store.loadReceiptGroup() }
        try await waitForHeldGroupResponse(gate, pending: pending)
        store.closeReceiptGroup()
        XCTAssertFalse(store.isLoadingReceiptGroup)
        await gate.release()
        await pending.value
        XCTAssertFalse(access.accessDenied)
        XCTAssertFalse(store.isCleared)
        XCTAssertNil(store.failure)
        XCTAssertNil(store.receiptGroup)
        XCTAssertEqual(store.detail?.summary, receipt.summary)

        await api.setGroupDetail(.failure(unauthorized))
        await store.loadReceiptGroup()
        XCTAssertTrue(access.accessDenied)
        XCTAssertTrue(store.isCleared)
        XCTAssertEqual(store.failure, unauthorized)
        XCTAssertNil(store.detail)
        XCTAssertFalse(store.isLoadingReceiptGroup)
    }

    func testRateLimitedGroupWaitsForRetryAfterAlsoWhenReceiptsIsOpenedAgain() async throws {
        actor RetryLog {
            var deadlines: [ContinuousClock.Instant] = []
            func record(_ deadline: ContinuousClock.Instant) { deadlines.append(deadline) }
        }
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        let clock = EvidenceTestClock()
        let start = clock.now
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
        await api.setGroupDetail(.failure(ReceiptError.rateLimited(retryAfter: 30)), recordingIn: cooldown)
        let log = RetryLog()
        let (releases, release) = AsyncStream.makeStream(of: Void.self)
        let first = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                       groupDetailCooldown: cooldown, groupRetrySleep: { deadline in
                                           await log.record(deadline)
                                           for await _ in releases {}
                                       })
        defer {
            release.finish()
            first.clear()
        }
        await first.load()
        await first.select(receipt.summary)
        await first.loadReceiptGroup()
        XCTAssertEqual(first.receiptGroupFailure, .rateLimited)
        XCTAssertTrue(first.isGroupRetryDelayed)
        try await waitUntil("30 s group retry sleep scheduled") { await log.deadlines.count >= 1 }
        let requested = await log.deadlines
        XCTAssertEqual(requested, [start.advanced(by: .seconds(30))])

        // Neither the sheet opened again nor a new Receipts screen asks early.
        await api.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()))
        first.closeReceiptGroup()
        await first.loadReceiptGroup()
        XCTAssertEqual(first.receiptGroupFailure, .rateLimited)
        let reopened = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                          groupDetailCooldown: cooldown, groupRetrySleep: { _ in for await _ in releases {} })
        defer { reopened.clear() }
        await reopened.load()
        await reopened.select(receipt.summary)
        await reopened.loadReceiptGroup()
        XCTAssertEqual(reopened.receiptGroupFailure, .rateLimited)
        XCTAssertTrue(reopened.isGroupRetryDelayed)
        var groupCalls = await api.calls.filter { $0 == .groupDetail(ReceiptDeviceGroupFixture.id) }
        XCTAssertEqual(groupCalls.count, 1)

        clock.advance(by: .seconds(30))
        release.finish()
        try await waitUntil("retry timers clear after 30 s cooldown") {
            !first.isGroupRetryDelayed && !reopened.isGroupRetryDelayed
        }
        await reopened.loadReceiptGroup()
        XCTAssertNotNil(reopened.receiptGroup)
        XCTAssertNil(reopened.receiptGroupFailure)
        groupCalls = await api.calls.filter { $0 == .groupDetail(ReceiptDeviceGroupFixture.id) }
        XCTAssertEqual(groupCalls.count, 2)
    }

    func testGroupRetryExtendsOnLongerCooldownAndCancelsOnClear() async throws {
        actor RetryLog {
            var deadlines: [ContinuousClock.Instant] = []
            var cancelledCount = 0
            func recordWait(_ deadline: ContinuousClock.Instant) -> Int {
                deadlines.append(deadline)
                return deadlines.count
            }
            func recordCancel() { cancelledCount += 1 }
        }
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        await api.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()))
        let clock = EvidenceTestClock()
        let start = clock.now
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
        let (firstRelease, releaseFirst) = AsyncStream.makeStream(of: Void.self)
        let log = RetryLog()
        let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                       groupDetailCooldown: cooldown, groupRetrySleep: { deadline in
                                           let n = await log.recordWait(deadline)
                                           if n == 1 {
                                               for await _ in firstRelease {}
                                           } else {
                                               do {
                                                   try await Task.sleep(for: .seconds(60))
                                               } catch {
                                                   await log.recordCancel()
                                                   throw error
                                               }
                                           }
                                       })
        defer {
            releaseFirst.finish()
            store.clear()
        }
        await store.load()
        await store.select(receipt.summary)
        await store.loadReceiptGroup()
        XCTAssertNotNil(store.receiptGroup)

        // Cooldown early-return clears a previously loaded group and starts a 5 s delay.
        cooldown.record(5, for: ReviewFixtures.scope, sessionCommitID: nil)
        await store.loadReceiptGroup()
        XCTAssertNil(store.receiptGroup)
        XCTAssertEqual(store.receiptGroupFailure, .rateLimited)
        XCTAssertTrue(store.isGroupRetryDelayed)

        try await waitUntil("initial 5 s group retry delay starts") { await log.deadlines.count >= 1 }
        let waitsAfterFirst = await log.deadlines
        XCTAssertEqual(waitsAfterFirst, [start.advanced(by: .seconds(5))])

        // While the 5 s sleep is running, an overlapping 429 extends the cooldown to 60 s.
        cooldown.record(60, for: ReviewFixtures.scope, sessionCommitID: nil)
        clock.advance(by: .seconds(5))
        releaseFirst.finish()

        // Waking after 5 s sees the extended deadline and re-delays until the 60 s instant.
        try await waitUntil("extended 60 s group retry deadline starts") { await log.deadlines.count >= 2 }
        let waitsAfterExtend = await log.deadlines
        XCTAssertEqual(waitsAfterExtend, [start.advanced(by: .seconds(5)), start.advanced(by: .seconds(60))])
        XCTAssertTrue(store.isGroupRetryDelayed)

        // Clearing the store cancels the sleep task immediately and resets the delayed state.
        store.clear()
        XCTAssertFalse(store.isGroupRetryDelayed)
        try await waitUntil("extended group retry delay cancels on clear") { await log.cancelledCount >= 1 }
    }

    func testShorterRetryAfterUsesActiveCooldownReplacesInFlightDelayAndCancelsOnAccessDenial() async throws {
        actor RetryLog {
            var deadlines: [ContinuousClock.Instant] = []
            var cancels: [ContinuousClock.Instant] = []
            func recordWait(_ deadline: ContinuousClock.Instant) { deadlines.append(deadline) }
            func recordCancel(_ deadline: ContinuousClock.Instant) { cancels.append(deadline) }
            func counts() -> (waits: Int, cancels: Int) { (deadlines.count, cancels.count) }
        }
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        let clock = EvidenceTestClock()
        let start = clock.now
        let cooldown = ReceiptDetailCooldown(now: { clock.now })
        let log = RetryLog()
        let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                       groupDetailCooldown: cooldown, groupRetrySleep: { deadline in
                                           await log.recordWait(deadline)
                                           do {
                                               try await Task.sleep(for: .seconds(60))
                                           } catch {
                                               await log.recordCancel(deadline)
                                               throw error
                                           }
                                       })
        defer { store.clear() }
        await store.load()
        await store.select(receipt.summary)

        // Start with a 10 s delay from an active cooldown.
        cooldown.record(10, for: ReviewFixtures.scope, sessionCommitID: nil)
        await store.loadReceiptGroup()
        try await waitUntil("10 s group retry delay starts") { await log.deadlines.count >= 1 }
        let initialWaits = await log.deadlines
        XCTAssertEqual(initialWaits, [start.advanced(by: .seconds(10))])

        // An overlapping 429 extends the cooldown to 60 s; calling loadReceiptGroup() replaces the 10 s sleep in flight.
        cooldown.record(60, for: ReviewFixtures.scope, sessionCommitID: nil)
        await store.loadReceiptGroup()
        try await waitUntil("10 s delay cancels and 60 s replacement starts") {
            let c = await log.counts()
            return c.cancels >= 1 && c.waits >= 2
        }
        let replacedCancels = await log.cancels
        let replacedWaits = await log.deadlines
        XCTAssertEqual(replacedCancels, [start.advanced(by: .seconds(10))])
        XCTAssertEqual(replacedWaits, [start.advanced(by: .seconds(10)), start.advanced(by: .seconds(60))])

        // Access-denial teardown (publish -> wipe) cancels the active retry timer and clears isGroupRetryDelayed.
        await api.setGroupDetail(.failure(ReceiptError.expiredDeviceToken))
        cooldown.clear()
        await store.loadReceiptGroup()
        XCTAssertTrue(store.isCleared)
        XCTAssertFalse(store.isGroupRetryDelayed)
        try await waitUntil("60 s delay cancels on access denial") { await log.cancels.count >= 2 }
        let finalCancels = await log.cancels
        XCTAssertEqual(finalCancels, [start.advanced(by: .seconds(10)), start.advanced(by: .seconds(60))])

        // A 429 catch carrying Retry-After: 0 while no cooldown is active does not start a delay timer.
        await api.setGroupDetail(.failure(ReceiptError.rateLimited(retryAfter: 0)))
        let zeroStore = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                           groupDetailCooldown: cooldown, groupRetrySleep: { _ in
                                               XCTFail("Zero delay with no active cooldown must not sleep")
                                           })
        defer { zeroStore.clear() }
        await zeroStore.load()
        await zeroStore.select(receipt.summary)
        await zeroStore.loadReceiptGroup()
        XCTAssertFalse(zeroStore.isGroupRetryDelayed)
        cooldown.record(0, for: ReviewFixtures.scope, sessionCommitID: nil)
        XCTAssertNil(cooldown.active(for: ReviewFixtures.scope, sessionCommitID: nil))

        // A 429 catch carrying Retry-After: 0 (or a shorter 5 s) while a 45 s cooldown is active
        // keeps the 45 s deadline through cooldown.record(...) and sleeps until that exact 45 s instant.
        let secondLog = RetryLog()
        let gate = ReviewResponseGate()
        await api.setGroupDetail(.failure(ReceiptError.rateLimited(retryAfter: 0)), gate: gate)
        let secondStore = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                             groupDetailCooldown: cooldown, groupRetrySleep: { deadline in
                                                 await secondLog.recordWait(deadline)
                                                 try await Task.sleep(for: .seconds(60))
                                             })
        defer { secondStore.clear() }
        await secondStore.load()
        await secondStore.select(receipt.summary)
        let loadTask = Task { await secondStore.loadReceiptGroup() }
        try await waitForHeldGroupResponse(gate, pending: loadTask)
        cooldown.record(45, for: ReviewFixtures.scope, sessionCommitID: nil)
        // Mirror BearerAuthMiddleware recording the overlapping shorter/zero 429s before throwing to the store.
        cooldown.record(5, for: ReviewFixtures.scope, sessionCommitID: nil)
        cooldown.record(0, for: ReviewFixtures.scope, sessionCommitID: nil)
        XCTAssertEqual(cooldown.remaining(for: ReviewFixtures.scope, sessionCommitID: nil), 45)
        await gate.release()
        await loadTask.value
        try await waitUntil("45 s delay starts from active cooldown") { await secondLog.deadlines.count >= 1 }
        let secondWaits = await secondLog.deadlines
        XCTAssertEqual(secondWaits, [start.advanced(by: .seconds(45))])

        // A positive cooldown recorded by the API boundary that expires before the 429 reaches the store
        // must not restart the full Retry-After timer.
        clock.advance(by: .seconds(50))
        XCTAssertNil(cooldown.active(for: ReviewFixtures.scope, sessionCommitID: nil))
        let expiredGate = ReviewResponseGate()
        await api.setGroupDetail(.failure(ReceiptError.rateLimited(retryAfter: 5)), gate: expiredGate,
                                 recordingIn: cooldown)
        let expiredStore = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                              groupDetailCooldown: cooldown, groupRetrySleep: { _ in
                                                  XCTFail("Already-expired recorded cooldown must not restart Retry-After")
                                              })
        defer { expiredStore.clear() }
        await expiredStore.load()
        await expiredStore.select(receipt.summary)
        let expiredLoadTask = Task { await expiredStore.loadReceiptGroup() }
        try await waitForHeldGroupResponse(expiredGate, pending: expiredLoadTask)
        clock.advance(by: .seconds(6))
        XCTAssertNil(cooldown.active(for: ReviewFixtures.scope, sessionCommitID: nil))
        await expiredGate.release()
        await expiredLoadTask.value
        XCTAssertEqual(expiredStore.receiptGroupFailure, .rateLimited)
        XCTAssertFalse(expiredStore.isGroupRetryDelayed)

        // A timer task scheduled before expiry that starts running only after the deadline has passed
        // (for example after app suspension) must skip sleeping and re-enable Try again immediately.
        let lateStore = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                           groupDetailCooldown: cooldown, groupRetrySleep: { _ in
                                               XCTFail("Timer starting after deadline must not sleep")
                                           })
        defer { lateStore.clear() }
        await lateStore.load()
        await lateStore.select(receipt.summary)
        cooldown.record(5, for: ReviewFixtures.scope, sessionCommitID: nil)
        await lateStore.loadReceiptGroup()
        XCTAssertTrue(lateStore.isGroupRetryDelayed)
        clock.advance(by: .seconds(6))
        try await waitUntil("late-starting retry timer clears without sleeping") { !lateStore.isGroupRetryDelayed }
    }

    func testReceiptGroupPaymentIsRemovedAndDoesNotReappearWithoutFetching() async throws {
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        await api.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()))
        let access = ReceiptGroupTestAccess()
        access.allowsPayment = true
        let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope,
                                       allowsGroupDetail: { true }, allowsGroupPayment: { access.allowsPayment })
        await store.load()
        await store.select(receipt.summary)
        await store.loadReceiptGroup()
        XCTAssertNotNil(store.receiptGroup?.linkedTransaction)
        access.allowsPayment = false
        store.updateMatchAccess()
        XCTAssertNotNil(store.receiptGroup)
        XCTAssertNil(store.receiptGroup?.linkedTransaction)
        access.allowsPayment = true
        store.updateMatchAccess()
        XCTAssertNil(store.receiptGroup?.linkedTransaction)
    }

    func testReceiptGroupShowsVisibleMembersWhenSomeAreInaccessible() async throws {
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        await api.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail(visibleMemberIndices: [0], memberCount: 1)))
        let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope,
                                       allowsGroupDetail: { true }, allowsGroupPayment: { true })
        await store.load()
        await store.select(receipt.summary)
        await store.loadReceiptGroup()
        let detail = try XCTUnwrap(store.receiptGroup)
        XCTAssertEqual(detail.members.map(\.id), [ReceiptDeviceGroupFixture.purchase])
        XCTAssertNil(detail.total)
        XCTAssertNil(detail.linkedTransaction)
    }

    func testGroupBadgeNeedsTheCapabilityAndAValidReference() async throws {
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let access = ReceiptGroupTestAccess()
        let store = ReceiptReviewStore(api: MockReceiptReviewAPI(), scope: ReviewFixtures.scope,
                                       allowsGroupDetail: { access.allowsGroup })
        await store.load()
        XCTAssertNil(store.groupBadge(for: receipt.summary))

        access.allowsGroup = true
        XCTAssertEqual(store.groupBadge(for: receipt.summary), ReceiptDeviceGroupFixture.reference)
        for group in [nil, ReceiptDeviceGroupReference(id: ReceiptDeviceGroupFixture.id, version: 3, memberCount: 0),
                      ReceiptDeviceGroupReference(id: "not-a-group", version: 3, memberCount: 2)] {
            receipt.summary.linkGroup = group
            XCTAssertNil(store.groupBadge(for: receipt.summary))
        }

        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        store.clear()
        XCTAssertNil(store.groupBadge(for: receipt.summary))
    }

    func testReceiptGroupFailureIsReportedAndClearedByRetryOrClosing() async throws {
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await api.setDetail(receipt)
        let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true })
        await store.load()
        await store.select(receipt.summary)

        let empty = try ReceiptDeviceGroupFixture.detail(visibleMemberIndices: [], memberCount: 0)
        // The receipt itself has left the group.
        let changed = try ReceiptDeviceGroupFixture.detail(visibleMemberIndices: [1], memberCount: 1)
        let results: [(Result<ReceiptDeviceGroupDetail, ReceiptError>, ReceiptGroupFailure)] = [
            (.success(empty), .empty), (.success(changed), .changed), (.failure(.unavailable), .unavailable),
            (.failure(.rateLimited(retryAfter: 5)), .rateLimited),
        ]
        for (result, expected) in results {
            await api.setGroupDetail(result)
            await store.loadReceiptGroup()
            XCTAssertEqual(store.receiptGroupFailure, expected)
            XCTAssertNil(store.receiptGroup)
            XCTAssertNil(store.failure)
        }

        await api.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()))
        await store.loadReceiptGroup()
        XCTAssertNil(store.receiptGroupFailure)
        XCTAssertNotNil(store.receiptGroup)

        await api.setGroupDetail(.failure(.unavailable))
        await store.loadReceiptGroup()
        XCTAssertNotNil(store.receiptGroupFailure)
        store.closeReceiptGroup()
        XCTAssertNil(store.receiptGroupFailure)
        XCTAssertEqual(store.detail?.summary, receipt.summary)
    }

    func testBudgetSwitchDropsHeldGroupResponseAndFailure() async throws {
        let responses: [Result<ReceiptDeviceGroupDetail, ReceiptError>] = [
            .success(try ReceiptDeviceGroupFixture.detail()), .failure(.unavailable), .failure(.forbidden),
        ]
        for response in responses {
            var receipt = ReviewFixtures.detail()
            receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
            let api = MockReceiptReviewAPI()
            await api.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
            await api.setDetail(receipt)
            let access = ReceiptGroupTestAccess()
            let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope, allowsGroupDetail: { true },
                                           isCurrent: { !access.budgetSwitched })
            await store.load()
            await store.select(receipt.summary)
            let gate = ReviewResponseGate()
            await api.setGroupDetail(response, gate: gate)
            let pending = Task { await store.loadReceiptGroup() }
            try await waitForHeldGroupResponse(gate, pending: pending)

            access.budgetSwitched = true
            await gate.release()
            await pending.value
            XCTAssertNil(store.receiptGroup)
            XCTAssertNil(store.receiptGroupFailure)
            XCTAssertFalse(store.isLoadingReceiptGroup)
            XCTAssertNil(store.groupBadge(for: receipt.summary))
            XCTAssertFalse(store.canOpenReceiptGroup)
        }
    }

    private let scope = ReviewFixtures.scope

    func testLinkIndicatorShowsBankDateAndAmountWhenAvailable() {
        XCTAssertEqual(
            ReceiptLinkIndicator(transaction: ReviewFixtures.linkedTransaction).text,
            "🏦 2026-11-23 · -12.34 PLN"
        )
        XCTAssertEqual(
            ReceiptLinkIndicator(transaction: ReviewFixtures.linkedTransaction).accessibilityDetails,
            "2026-11-23 · -12.34 PLN"
        )
        let transaction = BudgetReceiptLinkedTransactionWire(
            accountLabel: "Test account", bookingDate: nil, amount: nil, currency: nil
        )
        XCTAssertEqual(ReceiptLinkIndicator(transaction: transaction).text, "🏦")
        XCTAssertNil(ReceiptLinkIndicator(transaction: transaction).accessibilityDetails)
        XCTAssertNil(ReceiptLinkIndicator(transaction: nil).text)
        XCTAssertNil(ReceiptLinkIndicator(transaction: nil).accessibilityDetails)
    }

    func testLinkedReceiptCarriesListTransactionIntoReadOnlyDetail() async throws {
        let api = MockReceiptReviewAPI()
        var detail = ReviewFixtures.detail()
        detail.summary.linked = true
        var summary = detail.summary
        summary.linkedTransaction = ReviewFixtures.linkedTransaction
        let candidate = ReviewFixtures.candidate(strength: .id)
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(detail, candidates: [candidate])
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)

        XCTAssertEqual(store.detail?.summary.linkedTransaction, summary.linkedTransaction)
        XCTAssertEqual(store.receipts, [summary])
        XCTAssertFalse(store.canEditSelectedReceipt)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertTrue(store.candidates.isEmpty)
        store.selectCandidate(candidate)
        store.selectCandidate(nil)
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.hasLinkChoice)
        await store.confirmSelected()
        let group = try XCTUnwrap(store.groups.first)
        XCTAssertFalse(group.canConfirmWithoutLinking)
        await store.confirmMerchant(group)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list(nil), .detail(summary.receiptId)])
    }

    func testUpdatedLinkedDetailUsesOnlyCurrentTransactionData() async {
        let api = MockReceiptReviewAPI()
        var detail = ReviewFixtures.detail(version: 2)
        detail.summary.linked = true
        var summary = ReviewFixtures.summary()
        summary.linked = true
        summary.linkedTransaction = ReviewFixtures.linkedTransaction
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(detail)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)

        XCTAssertEqual(store.detail?.summary.version, 2)
        XCTAssertNil(store.detail?.summary.linkedTransaction)
        XCTAssertFalse(store.canConfirmSelected)

        let currentTransaction = BudgetReceiptLinkedTransactionWire(
            accountLabel: "Other test account", bookingDate: "2026-11-24", amount: "-20.00", currency: "EUR"
        )
        detail.summary.linkedTransaction = currentTransaction
        await api.setDetail(detail)
        await store.select(summary)

        XCTAssertEqual(store.detail?.summary.linkedTransaction, currentTransaction)
        XCTAssertFalse(store.canConfirmSelected)
    }

    func testStaleUnlinkedRowCannotConfirmAfterReceiptWasLinked() async throws {
        let api = MockReceiptReviewAPI()
        let staleSummary = ReviewFixtures.summary()
        await api.setPage(cursor: nil, receipts: [staleSummary], next: nil)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        let staleGroup = try XCTUnwrap(store.groups.first)

        var linkedDetail = ReviewFixtures.detail(version: 2)
        linkedDetail.summary.linked = true
        await api.setDetail(linkedDetail, candidates: [ReviewFixtures.candidate(strength: .id)])
        await store.select(staleSummary)
        XCTAssertEqual(store.failure, .versionConflict)
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()

        await api.setPage(cursor: nil, receipts: [linkedDetail.summary], next: nil)
        await store.load()
        await store.confirmMerchant(staleGroup)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list(nil), .detail(staleSummary.receiptId), .list(nil)])
    }

    func testUnknownMetadataRequiresManualLinkChoice() async throws {
        enum MetadataLocation: CaseIterable { case list, detail, evidence }
        for location in MetadataLocation.allCases {
            let api = MockReceiptReviewAPI()
            var summary = ReviewFixtures.summary()
            var detail = ReviewFixtures.detail()
            switch location {
            case .list:
                summary.sourceKind = .unknown
            case .detail:
                detail.summary.sourceKind = .unknown
            case .evidence:
                let payment = try JSONDecoder().decode(ReceiptPaymentEvidenceWire.self, from: ReviewFixtures.data([
                    "receipt_id": ReviewFixtures.ids[1], "receipt_date": NSNull(), "total_amount": NSNull(),
                    "fee_amount": NSNull(), "gateway": NSNull(), "gateway_status": "future-status",
                ]))
                detail.paymentEvidence = [payment]
            }
            let candidate = ReviewFixtures.candidate(strength: .id)
            await api.setPage(cursor: nil, receipts: [summary], next: nil)
            await api.setDetail(detail, candidates: [candidate])
            let store = ReceiptReviewStore(api: api, scope: scope)
            await store.load()
            await store.select(summary)

            XCTAssertEqual(store.candidates, [candidate])
            XCTAssertNil(store.selectedCandidate)
            XCTAssertFalse(store.canConfirmSelected)
            store.selectCandidate(candidate)
            XCTAssertTrue(store.canConfirmSelected)
        }
    }

    func testUnknownReceiptStatusBlocksPreselectionAndConfirmation() async throws {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        var detail = ReviewFixtures.detail()
        detail.summary.status = .unknown
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(detail, candidates: [ReviewFixtures.candidate(strength: .id)])
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)

        XCTAssertEqual(store.detail?.summary.status, .unknown)
        XCTAssertNil(store.failure)
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()
        await store.confirmMerchant(try XCTUnwrap(store.groups.first))
        let calls = await api.calls
        XCTAssertEqual(calls, [.list(nil), .detail(summary.receiptId), .detail(summary.receiptId)])
    }

    func testCandidateWithUnknownDirectionIsUnsignedAndRequiresManualLinkChoice() async {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        var candidate = ReviewFixtures.candidate(strength: .id)
        candidate.amount = "-12.34"
        candidate.creditDebitIndicator = .unknown
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(ReviewFixtures.detail(), candidates: [candidate])
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)

        XCTAssertEqual(store.candidates.first?.displayAmount, "12.34")
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canConfirmSelected)
        store.selectCandidate(candidate)
        XCTAssertTrue(store.canConfirmSelected)
    }

    func testUnknownReceiptKindExplainsDisabledSaveAndPreventsConfirmation() async throws {
        for unknownIsOnList in [true, false] {
            let api = MockReceiptReviewAPI()
            var summary = ReviewFixtures.summary()
            var detail = ReviewFixtures.detail()
            if unknownIsOnList {
                summary.receiptKind = .unknown
            } else {
                detail.summary.receiptKind = .unknown
            }
            let candidate = ReviewFixtures.candidate(strength: .id)
            await api.setPage(cursor: nil, receipts: [summary], next: nil)
            await api.setDetail(detail, candidates: [candidate])
            let store = ReceiptReviewStore(api: api, scope: scope)
            await store.load()
            await store.select(summary)

            XCTAssertTrue(store.canEditSelectedReceipt)
            XCTAssertTrue(store.hasUnknownSelectedReceiptKind)
            XCTAssertNil(store.selectedCandidate)
            XCTAssertEqual(store.confirmLineError, .rejected("incomplete_receipt"))
            XCTAssertFalse(store.canConfirmSelected)
            store.selectCandidate(candidate)
            XCTAssertFalse(store.canConfirmSelected)
            await store.confirmSelected()
            await store.confirmMerchant(try XCTUnwrap(store.groups.first))
            let confirms = await api.confirms
            XCTAssertTrue(confirms.isEmpty)
        }
    }

    func testListPaginatesDeduplicatesAndGroupsByMerchant() async {
        let api = MockReceiptReviewAPI()
        await api.setPage(cursor: nil, receipts: [
            ReviewFixtures.summary(0, shop: "Biedronka"),
            ReviewFixtures.summary(1, shop: "Variant", chain: "chain"),
        ], next: "next")
        await api.setPage(cursor: "next", receipts: [
            ReviewFixtures.summary(2, shop: "biedronka"),
            ReviewFixtures.summary(0, shop: "Duplicate"),
        ], next: "third")
        await api.setPage(cursor: "third", receipts: [
            ReviewFixtures.summary(3, shop: "Other", chain: "chain"),
        ], next: nil)
        let store = ReceiptReviewStore(api: api, scope: scope)

        await store.load()

        XCTAssertEqual(store.receipts.map(\.receiptId), [
            ReviewFixtures.ids[0], ReviewFixtures.ids[1], ReviewFixtures.ids[2], ReviewFixtures.ids[3],
        ])
        XCTAssertEqual(store.groups.map(\.name), ["Biedronka", "Variant"])
        XCTAssertEqual(store.groups.map { $0.receipts.count }, [2, 2])
        let calls = await api.calls
        XCTAssertEqual(calls, [.list(nil), .list("next"), .list("third")])
    }

    func testMixedStatusesHaveBadgesAndOnlyUnlinkedImportsCanConfirm() async throws {
        let api = MockReceiptReviewAPI()
        let statuses = ["imported", "needs_review", "draft", "future-status"]
        let receipts = try statuses.enumerated().map { index, status in
            var object = ReviewFixtures.summaryObject(index)
            object["status"] = status
            if status == "draft" { object["source_kind"] = "local_ocr" }
            return try JSONDecoder().decode(ReceiptReviewSummary.self, from: ReviewFixtures.data(object))
        }
        await api.setPage(cursor: nil, receipts: receipts, next: nil)
        for receipt in receipts {
            await api.setDetail(.init(summary: receipt, lines: [.init()]), candidates: [ReviewFixtures.candidate()])
        }
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()

        XCTAssertEqual(store.receipts, receipts)
        XCTAssertEqual(store.receipts.map { $0.status.reviewBadge.key }, ["Imported", "Needs review", "Draft", "Unknown"])
        XCTAssertEqual(store.receipts.map { $0.status.requiresWebReview }, [false, true, true, false])
        XCTAssertFalse(ReceiptMerchantGroup.group(Array(receipts.dropFirst()))[0].canConfirmWithoutLinking)
        for receipt in store.receipts {
            await store.select(receipt)
            XCTAssertEqual(store.detail?.summary, receipt)
            XCTAssertNil(store.failure)
            XCTAssertEqual(store.canEditSelectedReceipt, receipt.status == .imported)
            XCTAssertEqual(store.canConfirmSelected, receipt.status == .imported)
            if receipt.status != .imported {
                XCTAssertTrue(store.candidates.isEmpty)
                store.selectCandidate(nil)
                XCTAssertFalse(store.hasLinkChoice)
                await store.confirmSelected()
            }
        }
        let confirms = await api.confirms
        XCTAssertTrue(confirms.isEmpty)
    }

    func testCanonicalGroupLabelKeepsRawMerchantKeys() {
        var first = ReviewFixtures.summary(0, shop: "Original")
        var second = ReviewFixtures.summary(1, shop: "original")
        var third = ReviewFixtures.summary(2, shop: "Different")
        first.displayShopName = " \t\n"
        second.displayShopName = "Canonical"
        third.displayShopName = "Canonical"

        var groups = ReceiptMerchantGroup.group([first, second, third])
        XCTAssertEqual(groups.map(\.id), ["shop:original", "shop:different"])
        XCTAssertEqual(groups.map(\.name), ["Canonical", "Canonical"])
        XCTAssertEqual(groups.map { $0.receipts.count }, [2, 1])

        first.rawNip = "0000000023"
        second.rawNip = first.rawNip
        third.rawNip = first.rawNip
        third.chainKey = "chain"
        groups = ReceiptMerchantGroup.group([first, second, third])
        XCTAssertEqual(groups.map(\.id), ["nip:0000000023", "chain:chain"])
        XCTAssertEqual(groups.map(\.name), ["Canonical", "Canonical"])
    }

    func testDetailUsesListIssuerOnlyForTheSameVersion() async {
        let api = MockReceiptReviewAPI()
        var summary = ReviewFixtures.summary()
        summary.displayShopName = "Canonical"
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(ReviewFixtures.detail())
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()

        await store.select(summary)
        XCTAssertEqual(store.detail?.summary.shopNameForDisplay, "Canonical")
        await api.setDetail(ReviewFixtures.detail(shop: "Changed", version: 2))
        await store.select(summary)
        XCTAssertEqual(store.detail?.summary.shopNameForDisplay, "Changed")
    }

    func testSingleConfirmUsesPreselectedLinkAndExpectedVersion() async throws {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(ReviewFixtures.detail(version: 7), candidates: [ReviewFixtures.candidate()])
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)

        XCTAssertEqual(store.selectedCandidate?.entry, "entry-0")
        XCTAssertNil(store.totalAdjustment)
        await store.confirmSelected()

        let confirms = await api.confirms
        let request = try XCTUnwrap(confirms.first)
        XCTAssertEqual(request.expectedVersion, 7)
        XCTAssertEqual(request.link?.entryReference, "entry-0")
        XCTAssertEqual(request.link?.candidateToken, "candidate-0")
        XCTAssertNil(request.lines)
        XCTAssertTrue(store.receipts.isEmpty)
        XCTAssertEqual(store.outcomes.first?.status, .confirmed)
    }

    func testRemainderNoteKeepsPreselectedLinkAndConfirmsInOneTap() async throws {
        let api = MockReceiptReviewAPI()
        var detail = ReviewFixtures.detail(version: 4)
        detail.lines = [.init(grossLineTotal: "7.34", netLineTotal: "7.34", unitPriceRaw: "7.34")]
        let candidate = ReviewFixtures.candidate()
        await api.setPage(cursor: nil, receipts: [detail.summary], next: nil)
        await api.setDetail(detail, candidates: [candidate])
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(detail.summary)

        XCTAssertEqual(store.totalAdjustment, .remainder(amount: "5"))
        XCTAssertEqual(store.selectedCandidate, ReceiptForm.CandidateID(candidate))
        XCTAssertTrue(store.canConfirmSelected)
        await store.confirmSelected()

        let confirms = await api.confirms
        XCTAssertEqual(confirms.count, 1)
        let request = try XCTUnwrap(confirms.first)
        XCTAssertEqual(request.link?.accountId, candidate.accountId)
        XCTAssertEqual(request.link?.entryReference, candidate.entryReference)
        XCTAssertEqual(request.link?.candidateToken, candidate.candidateToken)
        XCTAssertEqual(request.lines?.map(\.rawName), ["Item", "Pozostałe / nierozpoznane pozycje"])
        XCTAssertEqual(request.lines?.map(\.netLineTotal), ["7.34", "5"])
        XCTAssertEqual(store.confirmedReceiptID, detail.summary.receiptId)
        XCTAssertNil(store.totalAdjustment)
    }

    func testRedactedLineShowsSummaryNoteAndIsNeverSent() async throws {
        let api = MockReceiptReviewAPI()
        var detail = ReviewFixtures.detail()
        detail.lines = [.init(grossLineTotal: "7.34", netLineTotal: "7.34", rawName: "[usunięto]")]
        await api.setPage(cursor: nil, receipts: [detail.summary], next: nil)
        await api.setDetail(detail)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(detail.summary)

        XCTAssertEqual(store.totalAdjustment, .summary(amount: "12.34"))
        XCTAssertTrue(store.canConfirmSelected)
        await store.confirmSelected()

        let confirms = await api.confirms
        let lines = try XCTUnwrap(confirms.first?.lines)
        XCTAssertEqual(lines.map(\.rawName), ["Tylko suma"])
        XCTAssertEqual(lines.map(\.netLineTotal), ["12.34"])
    }

    func testPaymentConfirmationDisablesSaveAndShowsMismatchBeforeTap() async {
        let api = MockReceiptReviewAPI()
        var detail = ReviewFixtures.detail()
        detail.summary.documentKind = .paymentConfirmation
        detail.lines = [.init(grossLineTotal: "7.34", netLineTotal: "7.34")]
        await api.setPage(cursor: nil, receipts: [detail.summary], next: nil)
        await api.setDetail(detail)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(detail.summary)

        XCTAssertNil(store.totalAdjustment)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertEqual(store.confirmLineError, .totalMismatch)
        await store.confirmSelected()

        let confirms = await api.confirms
        XCTAssertTrue(confirms.isEmpty)
    }

    func testMissingOrInvalidTotalDisablesSaveAndShowsReasonBeforeTap() async {
        let invalidTotals: [String?] = [nil, "", "invalid", "0.00", "-12.34"]
        for total in invalidTotals {
            let api = MockReceiptReviewAPI()
            var detail = ReviewFixtures.detail()
            detail.summary.totalAmount = total
            await api.setPage(cursor: nil, receipts: [detail.summary], next: nil)
            await api.setDetail(detail)
            let store = ReceiptReviewStore(api: api, scope: scope)
            await store.load()
            await store.select(detail.summary)

            XCTAssertNil(store.totalAdjustment)
            XCTAssertFalse(store.canConfirmSelected)
            XCTAssertEqual(store.confirmLineError, .invalidTotal)
            XCTAssertEqual(store.confirmLineError?.message.key, "The receipt total is missing or invalid.")
            await store.confirmSelected()

            let confirms = await api.confirms
            XCTAssertTrue(confirms.isEmpty)
        }
    }

    func testSingleConfirmWithoutMatchPermissionSendsNull() async throws {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(ReviewFixtures.detail(version: 9), candidates: [ReviewFixtures.candidate()])
        let store = ReceiptReviewStore(api: api, scope: scope, allowsMatching: { false })
        await store.load()
        await store.select(summary)

        XCTAssertFalse(store.canMatchReceipts)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertNil(store.selectedCandidate)
        store.selectCandidate(ReviewFixtures.candidate())
        XCTAssertNil(store.selectedCandidate)
        await store.confirmSelected()

        let confirms = await api.confirms
        let request = try XCTUnwrap(confirms.first)
        XCTAssertNil(request.link)
        XCTAssertEqual(request.expectedVersion, 9)
        XCTAssertFalse(ReceiptReviewGate.allowsMatching(
            ReviewFixtures.device(matching: false), capabilities: ReviewFixtures.capabilities(matching: false)
        ))
    }

    func testBulkConfirmIsSequentialCASAndReportsMixedOutcomes() async throws {
        let api = MockReceiptReviewAPI()
        let receipts = (0...2).map { ReviewFixtures.summary($0, shop: "Shop", version: 11 + $0) }
        await api.setPage(cursor: nil, receipts: receipts, next: nil)
        for index in 0...2 {
            var detail = ReviewFixtures.detail(index, version: 11 + index)
            if index == 0 { detail.summary.totalAmount = "10" }
            await api.setDetail(detail, candidates: [ReviewFixtures.candidate(index)])
        }
        await api.setConfirmError(ReviewFixtures.ids[1], .versionConflict)
        await api.setConfirmError(ReviewFixtures.ids[2], .alreadySubmitted)
        let firstGate = ReviewResponseGate()
        await api.holdConfirm(ReviewFixtures.ids[0], gate: firstGate)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()

        let bulk = Task { await store.confirmMerchant(store.groups[0]) }
        try await waitUntil("first merchant confirm is held") { await firstGate.isWaiting }
        var calls = await api.calls
        XCTAssertEqual(calls, [
            .list(nil), .detail(ReviewFixtures.ids[0]), .confirm(ReviewFixtures.ids[0], 11, nil),
        ])
        await firstGate.release()
        await bulk.value

        calls = await api.calls
        XCTAssertEqual(calls, [
            .list(nil),
            .detail(ReviewFixtures.ids[0]), .confirm(ReviewFixtures.ids[0], 11, nil),
            .detail(ReviewFixtures.ids[1]), .confirm(ReviewFixtures.ids[1], 12, nil),
            .detail(ReviewFixtures.ids[2]), .confirm(ReviewFixtures.ids[2], 13, nil),
        ])
        XCTAssertEqual(store.outcomes.map(\.status), [.confirmed, .failed, .alreadySubmitted])
        XCTAssertEqual(store.outcomes.map(\.code), ["confirmed", "budget_receipt_conflict", "already_submitted"])
        XCTAssertEqual(store.receipts.map(\.receiptId), [ReviewFixtures.ids[1]])
        let confirms = await api.confirms
        XCTAssertTrue(confirms.allSatisfy { $0.link == nil })
        XCTAssertEqual(confirms.first?.lines?.map(\.rawName), ["Tylko suma"])
        XCTAssertEqual(confirms.first?.lines?.map(\.netLineTotal), ["10"])
        XCTAssertEqual(store.outcomes.first?.adjustment, .summary(amount: "10"))
    }

    func testBulkSkipsReceiptsConfirmedLinkedOrChangedSinceListing() async throws {
        let api = MockReceiptReviewAPI()
        let receipts = (0...3).map { ReviewFixtures.summary($0, version: 3) }
        await api.setPage(cursor: nil, receipts: receipts, next: nil)
        var confirmed = ReviewFixtures.detail(0, version: 9)
        confirmed.summary.status = .confirmed
        confirmed.summary.linked = true
        await api.setDetail(confirmed)
        var linked = ReviewFixtures.detail(1, version: 5)
        linked.summary.linked = true
        await api.setDetail(linked)
        await api.setDetail(ReviewFixtures.detail(2, shop: "Different merchant", version: 4))
        await api.setDetail(ReviewFixtures.detail(3, version: 3))
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.confirmMerchant(try XCTUnwrap(store.groups.first))

        let confirms = await api.confirms
        XCTAssertEqual(confirms.map(\.receiptId), [ReviewFixtures.ids[3]])
        let request = try XCTUnwrap(confirms.first)
        XCTAssertNil(request.lines)
        XCTAssertNil(request.rawShopName)
        XCTAssertNil(request.rawNip)
        XCTAssertEqual(store.outcomes.map(\.status), [.alreadySubmitted, .failed, .failed, .confirmed])
        XCTAssertEqual(store.outcomes[2].code, "budget_receipt_conflict")
    }

    func testBulkMerchantConfirmsOnlyUnlinkedImportedRowsFromMixedGroup() async throws {
        let api = MockReceiptReviewAPI()
        var receipts = (0...3).map { ReviewFixtures.summary($0) }
        receipts[1].status = .needsReview
        receipts[2].status = .draft
        receipts[3].linked = true
        await api.setPage(cursor: nil, receipts: receipts, next: nil)
        await api.setDetail(ReviewFixtures.detail(), candidates: [ReviewFixtures.candidate()])
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()

        let group = try XCTUnwrap(store.groups.first)
        XCTAssertEqual(group.receipts, receipts)
        XCTAssertTrue(group.canConfirmWithoutLinking)
        await store.confirmMerchant(group)

        let calls = await api.calls
        XCTAssertEqual(calls, [.list(nil), .detail(receipts[0].receiptId), .confirm(receipts[0].receiptId, 1, nil)])
        XCTAssertEqual(store.receipts, Array(receipts.dropFirst()))
        XCTAssertEqual(store.groups.first?.canConfirmWithoutLinking, false)
    }

    func testBulkConfirmationTitleMatchesEligibleRows() {
        let imported = ReviewFixtures.summary(0)
        let anotherImport = ReviewFixtures.summary(1)
        let allImported = ReceiptMerchantGroup(id: "shop", receipts: [imported, anotherImport])
        XCTAssertEqual(allImported.bulkConfirmationTitle?.key, "Confirm all without linking")

        var draft = anotherImport
        draft.status = .draft
        var needsReview = anotherImport
        needsReview.status = .needsReview
        var linked = anotherImport
        linked.linked = true
        for excluded in [draft, needsReview, linked] {
            XCTAssertEqual(ReceiptMerchantGroup(id: "shop", receipts: [imported, excluded]).bulkConfirmationTitle?.key,
                           "Confirm imported without linking")
            XCTAssertNil(ReceiptMerchantGroup(id: "shop", receipts: [excluded]).bulkConfirmationTitle)
        }
        XCTAssertNil(ReceiptMerchantGroup(id: "unknown", receipts: [imported]).bulkConfirmationTitle)
    }

    func testInvoiceWithNoLinesSendsInvoiceNumberLineAndHidesNote() async throws {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        var invoice = ReviewFixtures.detail()
        invoice.summary.documentKind = .invoice
        invoice.summary.invoiceNumber = " INV-001 "
        invoice.lines = []
        invoice.summary.receiptTime = ""
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(invoice)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)
        XCTAssertNil(store.totalAdjustment)
        XCTAssertTrue(store.canConfirmSelected)
        await store.confirmSelected()

        let confirms = await api.confirms
        let request = try XCTUnwrap(confirms.first)
        XCTAssertNil(request.receiptTime)
        XCTAssertEqual(request.lines?.count, 1)
        let line = try XCTUnwrap(request.lines?.first)
        XCTAssertEqual(line.rawName, "INV-001")
        XCTAssertEqual(line.lineKind, .other)
        XCTAssertEqual(line.grossLineTotal, request.totalAmount)
        XCTAssertEqual(line.netLineTotal, request.totalAmount)
        XCTAssertEqual(line.discountAmount, "0")
        XCTAssertEqual(line.quantity, "1")
        XCTAssertNil(store.outcomes.first?.adjustment)
    }

    func testClearDropsLateConfirmFailure() async throws {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(ReviewFixtures.detail())
        await api.setConfirmError(summary.receiptId, .versionConflict)
        let gate = ReviewResponseGate()
        await api.holdConfirm(summary.receiptId, gate: gate)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()
        await store.select(summary)

        let confirmation = Task { await store.confirmSelected() }
        try await waitUntil("confirm response is held") { await gate.isWaiting }
        store.clear()
        await gate.release()
        await confirmation.value

        XCTAssertTrue(store.isCleared)
        XCTAssertTrue(store.outcomes.isEmpty)
        XCTAssertNil(store.failure)
    }

    func testClearDropsLateDetailResponse() async throws {
        let api = MockReceiptReviewAPI()
        let summary = ReviewFixtures.summary()
        await api.setPage(cursor: nil, receipts: [summary], next: nil)
        await api.setDetail(ReviewFixtures.detail(), candidates: [ReviewFixtures.candidate()])
        let gate = ReviewResponseGate()
        await api.holdDetail(summary.receiptId, gate: gate)
        let store = ReceiptReviewStore(api: api, scope: scope)
        await store.load()

        let selection = Task { await store.select(summary) }
        try await waitUntil("detail response is held") { await gate.isWaiting }
        store.clear()
        await gate.release()
        await selection.value

        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.receipts.isEmpty)
        XCTAssertTrue(store.candidates.isEmpty)
    }
}

@MainActor
final class ReceiptTransactionPickerStoreTests: XCTestCase {
    private let transaction = BudgetReceiptTransactionSearchItemWire(
        id: "receipt-scoped-first", date: "2026-11-25", amount: "12.34", currency: "PLN",
        accountLabel: "Test account", counterparty: "Shop"
    )

    func testPickerRequiresSearchAndMatchAccessAndAnEditableReceipt() async {
        for (status, search, matching) in [
            (ReceiptReviewSummary.StatusPayload.imported, false, true), (.imported, true, false),
            (.draft, true, true), (.needsReview, true, true),
        ] {
            let (store, api) = await makeStore(status: status, allowsSearch: { search }, allowsMatching: { matching })
            XCTAssertFalse(store.canPickTransaction)
            await store.searchTransactions("Shop")
            await store.confirmTransaction(transaction)
            XCTAssertEqual(store.transactionSearchState, .idle)
            let searches = await api.transactionSearches
            let confirms = await api.confirms
            XCTAssertTrue(searches.isEmpty)
            XCTAssertTrue(confirms.isEmpty)
        }
    }

    func testTextAndAmountFiltersPreserveServerOrderAcrossPages() async {
        let (store, api) = await makeStore()
        let second = BudgetReceiptTransactionSearchItemWire(
            id: "receipt-scoped-second", date: "2026-11-26", amount: "3", currency: "PLN", accountLabel: "Other account"
        )
        await api.setTransactionPage(.success(.init(items: [transaction], nextCursor: "next")))
        await api.setTransactionPage(.success(.init(items: [transaction, second], nextCursor: "next")), cursor: "next")

        XCTAssertTrue(store.canPickTransaction)
        await store.searchTransactions("  Shop ")
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        XCTAssertTrue(store.canLoadMoreTransactions)
        await store.loadMoreTransactions()
        XCTAssertEqual(store.transactionSearchState, .results([transaction, second]))
        XCTAssertFalse(store.canLoadMoreTransactions)

        await api.setTransactionPage(.success(.init(items: [])))
        await store.searchTransactions("12,34")
        XCTAssertEqual(store.transactionSearchState, .results([]))
        let searches = await api.transactionSearches
        XCTAssertEqual(searches, [
            .init(receiptId: ReviewFixtures.ids[0], amountMin: "0", query: "Shop", wide: true),
            .init(receiptId: ReviewFixtures.ids[0], amountMin: "0", cursor: "next", query: "Shop", wide: true),
            .init(receiptId: ReviewFixtures.ids[0], amountMin: "12.34", amountMax: "12.34", wide: true),
        ])
    }

    func testPickerV2UsesServerSortAndDropsAnInFlightPageWhenSortChanges() async {
        let (store, api) = await makeStore(allowsPickerV2: { true })
        let closestDate = BudgetReceiptTransactionSearchItemWire(
            id: "closest-date", date: "2026-11-22", amount: "12.30", currency: "PLN",
            accountLabel: "Test account", dateDeltaDays: 0
        )
        await api.setTransactionPage(.success(.init(items: [closestDate], nextCursor: "date-next")))
        await api.setTransactionPage(.success(.init(items: [transaction], nextCursor: "date-last")), cursor: "date-next")

        XCTAssertTrue(store.canUseTransactionPickerV2)
        await store.searchTransactions("Shop")
        XCTAssertEqual(store.transactionSearchState, .results([closestDate]))
        XCTAssertTrue(store.canLoadMoreTransactions)

        let gate = ReviewResponseGate()
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        let pending = Task { await store.loadMoreTransactions() }
        await waitForRequest(gate)

        await api.setTransactionPage(.success(.init(items: [transaction, closestDate])))
        await store.searchTransactions("Shop", sort: .amount)
        XCTAssertEqual(store.transactionSearchState, .results([transaction, closestDate]))
        await gate.release()
        await pending.value
        XCTAssertEqual(store.transactionSearchState, .results([transaction, closestDate]))
        XCTAssertFalse(store.canLoadMoreTransactions)

        let searches = await api.transactionSearches
        XCTAssertEqual(searches.map(\.sort), [.date, .date, .amount])
        XCTAssertEqual(searches.map(\.cursor), [nil, "date-next", nil])
    }

    func testPickerV2ShowsOccupiedRowsOnlyWhenToggledAndCannotConfirmThem() async {
        let (store, api) = await makeStore(allowsPickerV2: { true })
        let occupied = [ReceiptTransactionLink.Kind.receipt, .group, .transfer, .unknown].map { kind in
            BudgetReceiptTransactionSearchItemWire(
                id: kind.rawValue, amount: "12.34", currency: "PLN", accountLabel: "Test account",
                linkedTo: .init(kind: kind)
            )
        }
        await api.setTransactionPage(.success(.init(items: occupied + [transaction], nextCursor: "next")))

        await store.searchTransactions("Shop")
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        await store.searchTransactions("Shop", includeLinked: true)
        XCTAssertEqual(store.transactionSearchState, .results(occupied + [transaction]))
        XCTAssertTrue(store.canConfirmTransaction(transaction))
        for item in occupied {
            XCTAssertFalse(store.canConfirmTransaction(item))
            await store.confirmTransaction(item)
        }

        let gate = ReviewResponseGate()
        await api.setTransactionPage(.success(.init(items: [], nextCursor: "linked-next")), cursor: "next")
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        let pending = Task { await store.loadMoreTransactions() }
        await waitForRequest(gate)

        await api.setTransactionPage(.success(.init(items: occupied + [transaction])))
        await store.searchTransactions("Shop", includeLinked: false)
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        await gate.release()
        await pending.value
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        XCTAssertFalse(store.canLoadMoreTransactions)

        let searches = await api.transactionSearches
        let confirms = await api.confirms
        XCTAssertEqual(searches.map(\.includeLinked), [false, true, true, false])
        XCTAssertEqual(searches.map(\.cursor), [nil, nil, "next", nil])
        XCTAssertTrue(confirms.isEmpty)
    }

    func testUnknownPickerLinkIgnoresReceiptFieldsAndCannotBeConfirmed() async throws {
        let (store, api) = await makeStore(allowsPickerV2: { true })
        let response = """
            {"items":[
                {"id":"future-link","date":null,"amount":"12.34","amount_delta":null,"includes_fee":false,
                 "currency":"PLN","account_label":"Test account","counterparty":null,"title":null,
                 "linked_to":{"kind":"future","raw_shop_name":{"display":"Shop"},"receipt_date":123,
                              "evidence":[{"id":"other"}]}}
            ],"next_cursor":null}
            """
        let page = try JSONDecoder().decode(BudgetReceiptTransactionSearchResultWire.self, from: Data(response.utf8))
        let item = try XCTUnwrap(page.items.first)
        let link = try XCTUnwrap(item.linkedTo)
        XCTAssertEqual(link.kind, .unknown)
        XCTAssertNil(link.rawShopName)
        XCTAssertNil(link.receiptDate)
        XCTAssertNil(link.evidence)

        await api.setTransactionPage(.success(page))
        await store.searchTransactions("Shop", includeLinked: true)
        XCTAssertEqual(store.transactionSearchState, .results([item]))
        XCTAssertFalse(store.canConfirmTransaction(item))
    }

    func testPickerDayDeltaDisplayUsesTheSignedServerValue() {
        let locale = Locale(identifier: "en_US")
        let labels = [-3, 0, 4].map { days in
            BudgetReceiptTransactionSearchItemWire(
                id: "receipt-scoped", amount: "12.34", currency: "PLN", accountLabel: "Test account",
                dateDeltaDays: days
            ).localizedPickerDateDelta(locale: locale).map { String(localized: $0) }
        }
        XCTAssertEqual(labels, ["-3 d", "0 d", "+4 d"])
        XCTAssertNil(transaction.localizedPickerDateDelta(locale: locale))
    }

    func testEmptyQueryAndCancellationDuringDebounceSendNothing() async {
        let (store, api) = await makeStore(debounce: .seconds(60))
        let pending = Task { await store.searchTransactions("Shop") }
        for _ in 0..<1000 where store.transactionSearchState != .loading { await Task.yield() }
        XCTAssertEqual(store.transactionSearchState, .loading)
        await store.searchTransactions(" \n\t ")
        await pending.value
        XCTAssertEqual(store.transactionSearchState, .idle)
        let searches = await api.transactionSearches
        XCTAssertTrue(searches.isEmpty)
    }

    func testCancellingAnInFlightSearchDropsLateResults() async {
        let (store, api) = await makeStore()
        let gate = ReviewResponseGate()
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        await api.setTransactionPage(.success(.init(items: [transaction])))
        let pending = Task { await store.searchTransactions("Shop") }
        await waitForRequest(gate)

        store.cancelTransactionSearch()
        XCTAssertEqual(store.transactionSearchState, .idle)
        await gate.release()
        await pending.value
        XCTAssertEqual(store.transactionSearchState, .idle)
        XCTAssertFalse(store.canConfirmTransaction(transaction))
    }

    func testSupersededPickerV2VersionErrorDoesNotDowngradeTheNewSearch() async {
        let (store, api) = await makeStore(allowsPickerV2: { true })
        let gate = ReviewResponseGate()
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        await api.setTransactionPage(.failure(.unsupportedContractVersion))
        let pending = Task { await store.searchTransactions("Shop") }
        await waitForRequest(gate)

        await api.setTransactionPage(.success(.init(items: [transaction])))
        await store.searchTransactions("Shop", sort: .amount)
        await gate.release()
        await pending.value

        XCTAssertTrue(store.canUseTransactionPickerV2)
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        let searches = await api.transactionSearches
        XCTAssertEqual(searches.map(\.sort), [.date, .amount])
    }

    func testCancellingTheCallingTaskDropsAnInFlightResponse() async {
        let (store, api) = await makeStore()
        let gate = ReviewResponseGate()
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        await api.setTransactionPage(.success(.init(items: [transaction])))
        let pending = Task { await store.searchTransactions("Shop") }
        await waitForRequest(gate)

        pending.cancel()
        await gate.release()
        await pending.value
        XCTAssertEqual(store.transactionSearchState, .idle)
        XCTAssertFalse(store.canConfirmTransaction(transaction))
    }

    func testChangingReceiptsDropsAnOldSearchAndPreventsConfirmation() async {
        let (store, api) = await makeStore()
        let gate = ReviewResponseGate()
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        await api.setTransactionPage(.success(.init(items: [transaction])))
        let pending = Task { await store.searchTransactions("Shop") }
        await waitForRequest(gate)

        await store.select(ReviewFixtures.summary(1))
        await gate.release()
        await pending.value
        XCTAssertEqual(store.detailID, ReviewFixtures.ids[1])
        XCTAssertEqual(store.transactionSearchState, .idle)
        await store.confirmTransaction(transaction)
        let confirms = await api.confirms
        XCTAssertTrue(confirms.isEmpty)
    }

    func testRevokingSearchAccessDiscardsAnInFlightResponseAndBlocksNewCalls() async {
        let access = SearchAccess()
        let (store, api) = await makeStore(allowsSearch: { access.isAllowed })
        let gate = ReviewResponseGate()
        await api.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        await api.setTransactionPage(.success(.init(items: [transaction])))
        let pending = Task { await store.searchTransactions("Shop") }
        await waitForRequest(gate)

        access.isAllowed = false
        store.updateMatchAccess()
        await gate.release()
        await pending.value
        await store.searchTransactions("Other")
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertEqual(store.transactionSearchState, .idle)
        let searches = await api.transactionSearches
        XCTAssertEqual(searches.count, 1)
    }

    func testCurrencyMismatchCannotConfirm() async {
        let (store, api) = await makeStore()
        let mismatch = BudgetReceiptTransactionSearchItemWire(
            id: transaction.id, date: transaction.date, amount: transaction.amount,
            currency: "EUR", accountLabel: transaction.accountLabel
        )
        await api.setTransactionPage(.success(.init(items: [mismatch])))
        await store.searchTransactions("Shop")

        XCTAssertEqual(store.transactionSearchState, .results([mismatch]))
        XCTAssertFalse(store.transactionCurrencyMatches(mismatch))
        XCTAssertFalse(store.canConfirmTransaction(mismatch))
        await store.confirmTransaction(mismatch)
        let confirms = await api.confirms
        XCTAssertTrue(confirms.isEmpty)
    }

    func testTappingTwiceSendsOnlyTheManualLinkAndShowsLinkedOutcome() async throws {
        let (store, api) = await makeStore(allowsPickerV2: { true })
        let gate = ReviewResponseGate()
        await api.holdConfirm(ReviewFixtures.ids[0], gate: gate)
        await api.setTransactionPage(.success(.init(items: [transaction])))
        await store.searchTransactions("Shop")
        let pending = Task { await store.confirmTransaction(transaction) }
        await waitForRequest(gate)
        XCTAssertTrue(store.isBusy)
        await store.confirmTransaction(transaction)
        await gate.release()
        await pending.value

        let confirms = await api.confirms
        XCTAssertEqual(confirms.count, 1)
        let request = try XCTUnwrap(confirms.first)
        XCTAssertEqual(request.receiptId, ReviewFixtures.ids[0])
        XCTAssertEqual(request.expectedVersion, 1)
        XCTAssertEqual(request.link?.transactionId, transaction.id)
        XCTAssertNil(request.link?.entryReference)
        XCTAssertEqual(store.confirmedReceiptID, ReviewFixtures.ids[0])
        XCTAssertEqual(store.transactionSearchState, .idle)
        let message = try XCTUnwrap(store.outcomes.first?.linkOutcomeMessage)
        XCTAssertEqual(message.key, "Linked to transaction: %@ %@")
        let display = String(localized: message)
        XCTAssertTrue(display.contains("2026-11-25"))
        XCTAssertTrue(display.contains("12.34 PLN"))
    }

    func testSearchErrorsKeepTheReceiptOpen() async {
        let (store, api) = await makeStore()
        let errors: [ReceiptError] = [
            .from(status: 400, code: "invalid_request"), .from(status: 403, code: nil),
            .from(status: 409, code: "budget_requires_sqlite_users"),
        ]
        for error in errors {
            await api.setTransactionPage(.failure(error))
            await store.searchTransactions("Shop")
            XCTAssertEqual(store.transactionSearchState, .failed(error))
            XCTAssertTrue(store.canPickTransaction)
            XCTAssertEqual(store.detailID, ReviewFixtures.ids[0])
            XCTAssertNil(store.failure)
        }
    }

    func testSearchNotFoundInvalidatesTheCachedDetailAndRereadsIt() async throws {
        let (store, api) = await makeStore()
        let id = ReviewFixtures.ids[0]
        let gate = ReviewResponseGate()
        await api.holdDetail(id, gate: gate)
        defer { Task { await gate.release() } }
        await api.setTransactionPage(.failure(.notFound))
        await store.searchTransactions("Shop")
        try await waitUntil("the re-read detail is held") { await gate.isWaiting }

        // Hestia no longer has the receipt as loaded: nothing cached stays actionable while it is re-read.
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertEqual(store.transactionSearchState, .idle)
        XCTAssertEqual(store.detailID, id)

        await gate.release()
        try await waitUntil("the re-read to finish") { !store.isBusy }
        XCTAssertEqual(store.detail?.summary.receiptId, id)
        XCTAssertTrue(store.canPickTransaction)
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == .detail(id) }.count, 2)
    }

    func testRefusedRowStaysExcludedAcrossTheNotFoundRereadOfTheSameReceipt() async throws {
        let other = BudgetReceiptTransactionSearchItemWire(
            id: "receipt-scoped-other", date: "2026-11-26", amount: "12.34", currency: "PLN", accountLabel: "Test account"
        )
        let (store, api) = await makeStore()
        await api.setTransactionPage(.success(.init(items: [transaction, other])))
        await api.setConfirmError(ReviewFixtures.ids[0], .from(status: 409, code: "budget_receipt_tx_already_linked"))
        await store.searchTransactions("Shop")
        await store.confirmTransaction(transaction)
        XCTAssertEqual(store.transactionSearchState, .results([other]))

        await api.setTransactionPage(.failure(.notFound))
        await store.searchTransactions("Shop")
        try await waitUntil("the re-read to finish") { !store.isBusy && store.detail != nil }
        await api.setTransactionPage(.success(.init(items: [transaction, other])))
        await store.searchTransactions("Shop")
        XCTAssertEqual(store.transactionSearchState, .results([other]))
        XCTAssertFalse(store.canConfirmTransaction(transaction))

        // Opening the receipt again still starts from a clean exclusion list.
        await store.select(ReviewFixtures.summary())
        await store.searchTransactions("Shop")
        XCTAssertEqual(store.transactionSearchState, .results([transaction, other]))
    }

    func testConfirmErrorsKeepResultsAvailableToChooseAnotherTransaction() async {
        let (store, api) = await makeStore()
        await api.setTransactionPage(.success(.init(items: [transaction])))
        await store.searchTransactions("Shop")
        let errors: [ReceiptError] = [
            .from(status: 400, code: "invalid_request"), .from(status: 403, code: nil), .from(status: 404, code: nil),
            .from(status: 409, code: "budget_receipt_conflict"),
        ]
        for error in errors {
            await api.setConfirmError(ReviewFixtures.ids[0], error)
            await store.confirmTransaction(transaction)
            XCTAssertEqual(store.transactionConfirmError, error)
            XCTAssertEqual(store.transactionSearchState, .results([transaction]))
            XCTAssertTrue(store.canConfirmTransaction(transaction))
            XCTAssertNil(store.confirmedReceiptID)
            XCTAssertNil(store.failure)
        }
        XCTAssertEqual(store.transactionConfirmError, .versionConflict)
    }

    func testTakenOrStaleRefusalDropsTheRowAndNoSecondConfirmCanTargetIt() async {
        let other = BudgetReceiptTransactionSearchItemWire(
            id: "receipt-scoped-other", date: "2026-11-26", amount: "12.34", currency: "PLN", accountLabel: "Test account"
        )
        for code in ["budget_receipt_tx_already_linked", "budget_receipt_stale_source"] {
            let error = ReceiptError.from(status: 409, code: code)
            let (store, api) = await makeStore()
            await api.setTransactionPage(.success(.init(items: [transaction, other], nextCursor: "next")))
            await api.setTransactionPage(.success(.init(items: [transaction, other])), cursor: "next")
            await api.setConfirmError(ReviewFixtures.ids[0], error)
            await store.searchTransactions("Shop")
            await store.confirmTransaction(transaction)

            XCTAssertEqual(store.transactionConfirmError, error, code)
            XCTAssertEqual(store.transactionConfirmError?.reviewCode, code)
            XCTAssertEqual(store.transactionSearchState, .results([other]), code)
            XCTAssertFalse(store.canConfirmTransaction(transaction), code)
            XCTAssertTrue(store.canConfirmTransaction(other), code)
            XCTAssertNil(store.confirmedReceiptID)
            XCTAssertNil(store.failure)

            await store.confirmTransaction(transaction)
            // A later page or a new search for the same receipt doesn't bring the refused row back.
            await store.loadMoreTransactions()
            XCTAssertEqual(store.transactionSearchState, .results([other]), code)
            await api.setTransactionPage(.success(.init(items: [transaction, other])))
            await store.searchTransactions("12.34")
            XCTAssertEqual(store.transactionSearchState, .results([other]), code)
            await store.confirmTransaction(transaction)
            let confirms = await api.confirms
            XCTAssertEqual(confirms.map(\.link?.transactionId), [transaction.id], code)
        }
    }

    func testRefusalThatOutlivesItsResultSetDoesNotPruneTheNextSearch() async throws {
        for code in ["budget_receipt_tx_already_linked", "budget_receipt_stale_source"] {
            let (store, api) = await makeStore()
            let gate = ReviewResponseGate()
            await api.setTransactionPage(.success(.init(items: [transaction])))
            await api.setConfirmError(ReviewFixtures.ids[0], .from(status: 409, code: code))
            await api.holdConfirm(ReviewFixtures.ids[0], gate: gate)
            await store.searchTransactions("Shop")
            let pending = Task { await store.confirmTransaction(transaction) }
            do {
                try await waitUntil("the picked transaction's confirm is held") { await gate.isWaiting }
            } catch {
                await gate.release()
                await pending.value
                throw error
            }
            // The picker closes while the confirm is in flight; its answer belongs to the old result set.
            store.cancelTransactionSearch()
            await gate.release()
            await pending.value

            await api.setConfirmError(ReviewFixtures.ids[0], nil)
            await store.searchTransactions("Shop")
            XCTAssertEqual(store.transactionSearchState, .results([transaction]), code)
            XCTAssertTrue(store.canConfirmTransaction(transaction), code)
        }
    }

    /// Pins the session boundary: SessionBoundReceiptReviewAPI turns an old session's late refusal
    /// into a cancellation before any store sees it. The store-level generation guard is pinned
    /// separately by testRefusalThatOutlivesItsResultSetDoesNotPruneTheNextSearch.
    func testHeldRefusalReleasedAfterASessionSwitchPrunesNothingInTheNewSession() async throws {
        for code in ["budget_receipt_tx_already_linked", "budget_receipt_stale_source"] {
            let fixture = try ReviewAppFixture()
            var features = ReviewFixtures.features
            features.receiptDeviceTransactionSearch = true
            await fixture.connect(features: features)
            let review = fixture.review
            await review.setTransactionPage(.success(.init(items: [transaction])))
            await review.setConfirmError(ReviewFixtures.ids[0], .from(status: 409, code: code))
            let gate = ReviewResponseGate()
            await review.holdConfirm(ReviewFixtures.ids[0], gate: gate)

            let first = try XCTUnwrap(fixture.app.makeReceiptReviewStore(), code)
            await first.load()
            await first.select(ReviewFixtures.summary())
            await first.searchTransactions("Shop")
            XCTAssertEqual(first.transactionSearchState, .results([transaction]), code)
            let pending = Task { await first.confirmTransaction(transaction) }
            // Any failure below must still release the held refusal and drain its task, so a
            // failed assertion or unwrap never leaks the in-flight confirm into later tests.
            do {
                try await waitUntil("the refused confirm is held (\(code))") { await gate.isWaiting }

                // Sign out and back in while the refusal is still in flight.
                let signedOut = await fixture.app.signOut()
                XCTAssertTrue(signedOut, code)
                XCTAssertTrue(first.isCleared, code)
                await fixture.app.login(user: "u", password: "fake-password")
                XCTAssertEqual(fixture.app.phase, .ready, code)
                let second = try XCTUnwrap(fixture.app.makeReceiptReviewStore(), code)
                await second.load()
                await second.select(ReviewFixtures.summary())
                await second.searchTransactions("Shop")
                XCTAssertEqual(second.transactionSearchState, .results([transaction]), code)

                await gate.release()
                await pending.value

                // The old session's refusal neither prunes the new session's results nor revives the old store.
                XCTAssertEqual(second.transactionSearchState, .results([transaction]), code)
                XCTAssertTrue(second.canConfirmTransaction(transaction), code)
                XCTAssertNil(second.transactionConfirmError, code)
                XCTAssertTrue(first.isCleared, code)
                XCTAssertNil(first.transactionConfirmError, code)
                await second.searchTransactions("Shop")
                XCTAssertEqual(second.transactionSearchState, .results([transaction]), code)
                XCTAssertTrue(second.canConfirmTransaction(transaction), code)
                let confirms = await review.confirms
                XCTAssertEqual(confirms.map(\.link?.transactionId), [transaction.id], code)
            } catch {
                pending.cancel()
                await gate.release()
                await pending.value
                throw error
            }
        }
    }

    func testRefusedRowsResetWhenTheReceiptChanges() async {
        let (store, api) = await makeStore()
        await api.setTransactionPage(.success(.init(items: [transaction])))
        await api.setConfirmError(ReviewFixtures.ids[0], .alreadyLinked)
        await store.searchTransactions("Shop")
        await store.confirmTransaction(transaction)
        XCTAssertEqual(store.transactionSearchState, .results([]))

        await store.select(ReviewFixtures.summary(1))
        XCTAssertEqual(store.detailID, ReviewFixtures.ids[1])
        await store.searchTransactions("Shop")
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        XCTAssertTrue(store.canConfirmTransaction(transaction))

        await store.select(ReviewFixtures.summary(0))
        XCTAssertEqual(store.detailID, ReviewFixtures.ids[0])
        await store.searchTransactions("Shop")
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        XCTAssertTrue(store.canConfirmTransaction(transaction))
    }

    func testAlreadySubmittedDoesNotClaimTheChosenTransactionWasLinked() async {
        let (store, api) = await makeStore()
        await api.setTransactionPage(.success(.init(items: [transaction])))
        await api.setConfirmError(ReviewFixtures.ids[0], .alreadySubmitted)
        await store.searchTransactions("Shop")
        await store.confirmTransaction(transaction)

        XCTAssertEqual(store.confirmedReceiptID, ReviewFixtures.ids[0])
        XCTAssertEqual(store.outcomes.first?.status, .alreadySubmitted)
        XCTAssertNil(store.outcomes.first?.linkOutcomeMessage)
    }

    @MainActor private final class SearchAccess {
        var isAllowed = true
    }

    private func makeStore(
        status: ReceiptReviewSummary.StatusPayload = .imported,
        debounce: Duration = .zero,
        allowsSearch: @escaping @MainActor () -> Bool = { true },
        allowsPickerV2: @escaping @MainActor () -> Bool = { false },
        allowsMatching: @escaping @MainActor () -> Bool = { true }
    ) async -> (ReceiptReviewStore, MockReceiptReviewAPI) {
        let api = MockReceiptReviewAPI()
        var receipt = ReviewFixtures.detail()
        receipt.summary.status = status
        await api.setPage(cursor: nil, receipts: [receipt.summary, ReviewFixtures.summary(1)], next: nil)
        await api.setDetail(receipt)
        let store = ReceiptReviewStore(
            api: api, scope: ReviewFixtures.scope, allowsMatching: allowsMatching,
            allowsTransactionSearch: allowsSearch, allowsTransactionPickerV2: allowsPickerV2,
            transactionSearchDebounce: debounce
        )
        await store.load()
        await store.select(receipt.summary)
        return (store, api)
    }

    private func waitForRequest(_ gate: ReviewResponseGate) async {
        for _ in 0..<1000 {
            if await gate.isWaiting { return }
            await Task.yield()
        }
        XCTFail("Expected the request to reach the API")
    }
}

@MainActor
private final class ReviewAppFixture {
    let mock = MockHestiaAPI()
    let review = MockReceiptReviewAPI()
    let pairingAPI = ReviewPairingStub()
    let tokens: MemoryDeviceTokenStore
    let pairing: ReceiptPairing
    let session: CredentialSessionStore
    let app: AppState

    init(enabled: Bool = true, matching: Bool = true, provenance: DeviceTokenProvenance = .exchanged) throws {
        let device = ReviewFixtures.device(matching: matching, provenance: provenance)
        tokens = MemoryDeviceTokenStore(device)
        session = try testCredentialSessionStore(origin: ReviewFixtures.origin, token: "session-token")
        pairing = ReceiptPairing(api: pairingAPI, store: tokens, serverURL: { ReviewFixtures.origin })
        app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { AsyncStream { $0.finish() } })
        app.receiptReviewEnabled = enabled
    }

    func connect(features: ServerFeatures = ReviewFixtures.features) async {
        await mock.setFeatures(features)
        await mock.setCapabilities(ReviewFixtures.capabilities())
        await mock.setReceiptReviewStub(review)
        await review.setPage(cursor: nil, receipts: [ReviewFixtures.summary()], next: nil)
        await app.connect()
    }
}

private actor ReviewPairingStub: DevicePairingAPI {
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        let actor = session.actor ?? "u"
        return .init(credential: fakeDeviceToken, scope: .device, actor: actor, owner: actor,
                     ownerKey: ReviewFixtures.ownerKey,
                     issuedPermissions: [
                        Permission.budgetReceiptsAdd.rawValue, Permission.budgetReceiptsView.rawValue,
                        Permission.budgetReceiptsEdit.rawValue,
                        Permission.budgetReceiptsMatch.rawValue,
                     ])
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {}
}

@MainActor
final class ReceiptReviewGateTests: XCTestCase {
    func testEntryRequiresFlagCapabilitiesAndExchangedToken() async throws {
        let disabled = try ReviewAppFixture(enabled: false)
        await disabled.connect()
        XCTAssertTrue(AppConfig.receiptReviewEnabled)
        XCTAssertTrue(AppConfig.receiptReviewEnabledForBuild)
        XCTAssertFalse(disabled.app.receiptReviewEnabled)
        XCTAssertNil(disabled.app.receiptReviewAPI)
        XCTAssertNil(disabled.app.makeReceiptReviewStore())
        let disabledCalls = await disabled.review.calls
        XCTAssertEqual(disabledCalls, [])

        XCTAssertFalse(ReceiptReviewGate.allowsDevice(
            ReviewFixtures.device(provenance: .legacyPasswordLogin), origin: ReviewFixtures.origin, actor: "u",
            capabilities: ReviewFixtures.capabilities()
        ))

        let noMatch = try ReviewAppFixture(matching: false)
        await noMatch.connect()
        let store = try XCTUnwrap(noMatch.app.makeReceiptReviewStore())
        XCTAssertNotNil(noMatch.app.receiptReviewAPI)
        XCTAssertFalse(store.canMatchReceipts)
    }

    func testWithdrawnDeviceSearchClosesPickerWhilePermissionRefreshIsPending() async throws {
        let fixture = try ReviewAppFixture()
        await fixture.connect(features: .init(
            authContract: 2, features: [.capabilities, .deviceExchange], qrOrigin: nil, isLegacy: false,
            receiptDeviceTransactionSearch: true
        ))
        let session = try XCTUnwrap(fixture.session.currentSnapshot())
        let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        await store.load()
        await store.select(ReviewFixtures.summary())
        XCTAssertTrue(store.canPickTransaction)
        XCTAssertNotNil(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresTransactionSearch: true
        ))

        await fixture.mock.setFeatures(ReviewFixtures.features)
        await fixture.mock.setCapabilitiesError(.timedOut)
        await fixture.mock.setHoldCapabilities()
        defer { Task { await fixture.mock.releaseCapabilities() } }
        let refresh = Task { await fixture.app.refresh() }
        try await waitUntil("the held permission request") { await fixture.mock.isCapabilitiesHeld }
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertNil(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresTransactionSearch: true
        ))
        XCTAssertTrue(store.canMatchReceipts)
        XCTAssertNotNil(fixture.app.receiptReviewAPI)

        await fixture.mock.releaseCapabilities()
        await refresh.value
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertTrue(store.canMatchReceipts)
        XCTAssertFalse(store.isCleared)
    }

    func testPickerDowngradeDiscardsV2CursorsBeforePermissionRefreshFinishes() async throws {
        let fixture = try ReviewAppFixture()
        var features = ReviewFixtures.features
        features.receiptDeviceTransactionSearch = true
        features.receiptDeviceTransactionPickerV2 = true
        await fixture.connect(features: features)
        let session = try XCTUnwrap(fixture.session.currentSnapshot())
        let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        let transaction = BudgetReceiptTransactionSearchItemWire(
            id: "receipt-scoped", amount: "12.34", currency: "PLN", accountLabel: "Test account"
        )
        await fixture.review.setTransactionPage(.success(.init(items: [transaction], nextCursor: "v2-next")))
        await store.load()
        await store.select(ReviewFixtures.summary())
        await store.searchTransactions("Shop", sort: .amount, includeLinked: true)
        XCTAssertTrue(store.canUseTransactionPickerV2)
        XCTAssertTrue(store.canLoadMoreTransactions)

        let gate = ReviewResponseGate()
        let late = BudgetReceiptTransactionSearchItemWire(
            id: "v2-late", amount: "12.34", currency: "PLN", accountLabel: "Test account"
        )
        await fixture.review.setTransactionPage(.success(.init(items: [late], nextCursor: "v2-last")), cursor: "v2-next")
        await fixture.review.holdTransactionSearch(ReviewFixtures.ids[0], gate: gate)
        defer { Task { await gate.release() } }
        let pending = Task { await store.loadMoreTransactions() }
        try await waitUntil("the in-flight v2 page") { await gate.isWaiting }

        features.receiptDeviceTransactionPickerV2 = false
        await fixture.mock.setFeatures(features)
        await fixture.mock.setCapabilitiesError(.timedOut)
        await fixture.mock.setHoldCapabilities()
        defer { Task { await fixture.mock.releaseCapabilities() } }
        let refresh = Task { await fixture.app.refresh() }
        try await waitUntil("the held permission request") { await fixture.mock.isCapabilitiesHeld }

        XCTAssertTrue(store.canPickTransaction)
        XCTAssertFalse(store.canUseTransactionPickerV2)
        XCTAssertFalse(store.canLoadMoreTransactions)
        XCTAssertEqual(store.transactionSearchState, .idle)
        XCTAssertNil(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresTransactionPickerV2: true
        ))
        await store.loadMoreTransactions()
        await fixture.review.setTransactionPage(.success(.init(items: [transaction])))
        await store.searchTransactions("Shop", sort: .amount, includeLinked: true)
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        await gate.release()
        await pending.value
        XCTAssertEqual(store.transactionSearchState, .results([transaction]))
        XCTAssertFalse(store.canLoadMoreTransactions)
        XCTAssertTrue(store.canConfirmTransaction(transaction))

        let searches = await fixture.review.transactionSearches
        XCTAssertEqual(searches.map(\.sort), [.amount, .amount, nil])
        XCTAssertEqual(searches.map(\.includeLinked), [true, true, nil])
        XCTAssertEqual(searches.map(\.cursor), [nil, "v2-next", nil])

        await fixture.mock.releaseCapabilities()
        await refresh.value
        XCTAssertTrue(store.canPickTransaction)
        XCTAssertFalse(store.canUseTransactionPickerV2)
    }

    func testEvidenceDetailCooldownSurvivesReopeningReceiptsAndClearsOnSignOut() async throws {
        let fixture = try ReviewAppFixture()
        var features = ReviewFixtures.features
        features.receiptDeviceTransactionSearch = true
        features.receiptDeviceEvidence = true
        await fixture.connect(features: features)
        let session = try XCTUnwrap(fixture.session.currentSnapshot())
        let token = try XCTUnwrap(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresEvidence: true
        ))
        let scope = ReceiptSessionScope(origin: session.origin, actor: session.actor, ownerKey: token.ownerKey,
                                        credential: token.credential)
        let source = ReviewFixtures.detail()
        await fixture.review.setEvidenceError(.rateLimited(retryAfter: 30), recordingIn: fixture.pairing,
                                              sessionCommitID: session.commitID)
        let first = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        await first.load()
        await first.select(source.summary)
        XCTAssertEqual(first.failure, .rateLimited(retryAfter: 30))

        await fixture.review.setEvidenceError(nil)
        let reopened = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        await reopened.load()
        await reopened.select(source.summary)
        guard case .rateLimited = reopened.failure else { return XCTFail("Expected the cooldown to hold") }
        XCTAssertNil(reopened.detail)
        let calls = await fixture.review.calls
        XCTAssertEqual(calls.filter { $0 == .evidenceDetail(source.summary.receiptId) }.count, 1)
        XCTAssertFalse(calls.contains(.detail(source.summary.receiptId)))
        XCTAssertNotNil(fixture.pairing.evidenceDetailCooldown.remaining(for: scope, sessionCommitID: session.commitID))

        await fixture.app.signOut()
        XCTAssertNil(fixture.pairing.evidenceDetailCooldown.remaining(for: scope, sessionCommitID: session.commitID))
    }

    func testGroupCooldownHoldsForAReopenedReviewAndClearsOnSignOut() async throws {
        let fixture = try ReviewAppFixture()
        var features = ReviewFixtures.features
        features.receiptDeviceGroupDetail = true
        await fixture.connect(features: features)
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        await fixture.review.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await fixture.review.setDetail(receipt)
        await fixture.review.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()))
        let session = try XCTUnwrap(fixture.session.currentSnapshot())
        let token = try XCTUnwrap(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresGroupDetail: true
        ))
        let scope = ReceiptSessionScope(origin: session.origin, actor: session.actor, ownerKey: token.ownerKey,
                                        credential: token.credential)
        fixture.pairing.recordGroupDetailRateLimit(30, for: scope, sessionCommitID: session.commitID)

        let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        await store.load()
        await store.select(receipt.summary)
        await store.loadReceiptGroup()
        XCTAssertEqual(store.receiptGroupFailure, .rateLimited)
        let calls = await fixture.review.calls
        XCTAssertFalse(calls.contains(.groupDetail(ReceiptDeviceGroupFixture.id)))

        await fixture.app.signOut()
        XCTAssertNil(fixture.pairing.groupDetailCooldown.remaining(for: scope, sessionCommitID: session.commitID))
    }

    func testWithdrawnDeviceEvidenceStopsAttachWhilePermissionRefreshIsPending() async throws {
        let fixture = try ReviewAppFixture()
        var features = ReviewFixtures.features
        features.receiptDeviceTransactionSearch = true
        features.receiptDeviceEvidence = true
        await fixture.connect(features: features)
        let session = try XCTUnwrap(fixture.session.currentSnapshot())
        let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        let api = try XCTUnwrap(fixture.app.receiptReviewAPI)
        let source = ReviewFixtures.detail()
        var target = ReviewFixtures.detail(1)
        target.summary.status = .confirmed
        target.summary.linked = true
        await fixture.review.setDetail(target)
        await fixture.review.setEvidenceDetail(.init(receipt: source, evidenceTarget: .init(
            receiptId: target.summary.receiptId, version: target.summary.version,
            rawShopName: "Suggested shop", receiptDate: "2026-11-22"
        )))
        await store.load()
        await store.select(source.summary)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        XCTAssertTrue(store.canAttachEvidence)
        XCTAssertTrue(store.canPickTransaction)
        XCTAssertNotNil(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresEvidence: true
        ))
        let previewCalls = await fixture.review.calls
        XCTAssertEqual(previewCalls, [.list(nil), .evidenceDetail(source.summary.receiptId), .detail(target.summary.receiptId)])

        features.receiptDeviceEvidence = false
        await fixture.mock.setFeatures(features)
        await fixture.mock.setCapabilitiesError(.timedOut)
        await fixture.mock.setHoldCapabilities()
        defer { Task { await fixture.mock.releaseCapabilities() } }
        let refresh = Task { await fixture.app.refresh() }
        try await waitUntil("the held permission request") { await fixture.mock.isCapabilitiesHeld }

        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertFalse(store.canAttachEvidence)
        XCTAssertTrue(store.canPickTransaction)
        XCTAssertNil(fixture.pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true, requiresEvidence: true
        ))
        await store.attachEvidence(suggestion)
        do {
            _ = try await api.attachReceiptEvidence(suggestion.request, scope: ReviewFixtures.scope)
            XCTFail("Expected withdrawn evidence access to cancel the request")
        } catch is CancellationError {
            // An existing API reference cannot send after the capability is withdrawn.
        }
        let callsWhilePending = await fixture.review.calls
        XCTAssertEqual(callsWhilePending, previewCalls)

        await fixture.mock.releaseCapabilities()
        await refresh.value
        XCTAssertFalse(store.canAttachEvidence)
        XCTAssertTrue(store.canPickTransaction)
        XCTAssertFalse(store.isCleared)
    }

    func testCurrentGrantsMustBelongToTheTokenLedger() {
        let ownToken = ReviewFixtures.device()
        let delegatedToken = ReviewFixtures.device(owner: "other")
        let reviewGrants: Set<Permission> = [.budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit]
        let delegatedGrants: Set<Permission> = [.budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsMatch]
        let capabilities = Capabilities(
            user: "u",
            ownBudget: .init(permissions: reviewGrants, canView: true, canUseReceipts: true, canManageDevices: true),
            delegatedReceipts: .init(permissions: delegatedGrants, canUse: true)
        )
        XCTAssertTrue(ReceiptReviewGate.allowsDevice(
            ownToken, origin: ReviewFixtures.origin, actor: "u", capabilities: capabilities
        ))
        XCTAssertFalse(ReceiptReviewGate.allowsMatching(ownToken, capabilities: capabilities))
        XCTAssertFalse(ReceiptReviewGate.allowsDevice(
            delegatedToken, origin: ReviewFixtures.origin, actor: "u", capabilities: capabilities
        ))

        let delegatedOnly = Capabilities(user: "u", delegatedReceipts: .init(permissions: reviewGrants, canUse: true))
        XCTAssertTrue(ReceiptReviewGate.allowsDevice(
            delegatedToken, origin: ReviewFixtures.origin, actor: "u", capabilities: delegatedOnly
        ))
    }

    func test401And403TearDownAndClearReceipts() async throws {
        for error in [ReceiptError.api(.unauthorized), .forbidden] {
            let fixture = try ReviewAppFixture()
            await fixture.connect()
            let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
            await store.load()
            XCTAssertEqual(store.receipts.count, 1)
            await fixture.review.setDetailError(ReviewFixtures.ids[0], error)

            await store.select(ReviewFixtures.summary())

            XCTAssertTrue(store.isCleared)
            XCTAssertTrue(store.receipts.isEmpty)
            XCTAssertNil(store.detail)
            let calls = await fixture.review.calls
            await store.load()
            let callsAfterRetry = await fixture.review.calls
            XCTAssertEqual(callsAfterRetry, calls)
        }
    }

    func testSessionSwitchesClearDowngradedStoreAndDropLateResponses() async throws {
        for scenario in ["sign out", "account", "origin"] {
            let fixture = try ReviewAppFixture()
            await fixture.connect()
            let summary = ReviewFixtures.summary()
            await fixture.review.setDetail(ReviewFixtures.detail(), candidates: [ReviewFixtures.candidate()])
            let gate = ReviewResponseGate()
            await fixture.review.holdDetail(summary.receiptId, gate: gate)
            await fixture.review.rejectMultiStatusLists()
            let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
            await store.load()
            let listFilters = await fixture.review.listFilters
            XCTAssertEqual(listFilters, [.needsAction, .imported])
            let selection = Task { await store.select(summary) }
            try await waitUntil("held review response before \(scenario)") { await gate.isWaiting }

            switch scenario {
            case "sign out":
                let signedOut = await fixture.app.signOut()
                XCTAssertTrue(signedOut)
            case "account": await fixture.app.login(user: "other", password: "fake-password")
            case "origin": XCTAssertTrue(fixture.app.saveAndConnect("https://hestia.example:8443"))
            default: XCTFail("Unknown scenario")
            }
            XCTAssertTrue(store.isCleared, scenario)
            await gate.release()
            await selection.value

            XCTAssertNil(store.detail, scenario)
            XCTAssertTrue(store.receipts.isEmpty, scenario)
            XCTAssertTrue(store.candidates.isEmpty, scenario)
            await store.load()
            let filtersAfterSwitch = await fixture.review.listFilters
            XCTAssertEqual(filtersAfterSwitch, listFilters, scenario)
        }
    }

    func testSessionSwitchClearsReviewAndDropsHeldGroupResponse() async throws {
        for scenario in ["sign out", "account", "origin"] {
            try await checkSwitchDropsHeldGroupResponse(scenario)
        }
    }

    private func checkSwitchDropsHeldGroupResponse(_ scenario: String) async throws {
        let fixture = try ReviewAppFixture()
        var features = ReviewFixtures.features
        features.receiptDeviceGroupDetail = true
        await fixture.connect(features: features)
        var receipt = ReviewFixtures.detail()
        receipt.summary.linkGroup = ReceiptDeviceGroupFixture.reference
        await fixture.review.setPage(cursor: nil, receipts: [receipt.summary], next: nil)
        await fixture.review.setDetail(receipt)
        let store = try XCTUnwrap(fixture.app.makeReceiptReviewStore())
        await store.load()
        await store.select(receipt.summary)
        XCTAssertEqual(store.detail?.summary.receiptId, receipt.summary.receiptId)
        guard store.canOpenReceiptGroup else {
            return XCTFail("Expected the selected receipt to expose its group")
        }
        let gate = ReviewResponseGate()
        await fixture.review.setGroupDetail(.success(try ReceiptDeviceGroupFixture.detail()), gate: gate)
        let pending = Task { await store.loadReceiptGroup() }
        try await waitForHeldGroupResponse(gate, pending: pending)

        switch scenario {
        case "sign out":
            let signedOut = await fixture.app.signOut()
            XCTAssertTrue(signedOut)
        case "account": await fixture.app.login(user: "other", password: "fake-password")
        case "origin": XCTAssertTrue(fixture.app.saveAndConnect("https://hestia.example:8443"))
        default: XCTFail("Unknown scenario")
        }
        XCTAssertTrue(store.isCleared, scenario)
        XCTAssertFalse(store.isLoadingReceiptGroup, scenario)
        await gate.release()
        await pending.value
        XCTAssertNil(store.receiptGroup, scenario)
        XCTAssertNil(store.receiptGroupFailure, scenario)
        XCTAssertNil(store.detail, scenario)
        XCTAssertTrue(store.receipts.isEmpty, scenario)
    }
}

private actor ReviewTransport: ClientTransport {
    let responses: [(status: Int, body: Data)]
    private(set) var requests: [(request: HTTPRequest, body: Data)] = []

    init(_ responses: [(Int, Data)]) {
        self.responses = responses
    }

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let data = if let body { try await Data(collecting: body, upTo: 16 * 1024) } else { Data() }
        let index = requests.count
        requests.append((request, data))
        guard responses.indices.contains(index) else { throw URLError(.badServerResponse) }
        let reply = responses[index]
        var response = HTTPResponse(status: .init(code: reply.status))
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody([UInt8](reply.body)))
    }
}

@MainActor
final class ReceiptReviewClientTests: XCTestCase {
    private func client(
        _ transport: any ClientTransport,
        enabled: @escaping @Sendable () -> Bool = { true },
        matching: Bool = true,
        provenance: DeviceTokenProvenance = .exchanged,
        features: ServerFeatures = ReviewFixtures.features
    ) throws -> APIClient {
        let session = try testCredentialSessionStore(origin: ReviewFixtures.origin, token: "session-token")
        let pairing = ReceiptPairing(
            store: MemoryDeviceTokenStore(ReviewFixtures.device(matching: matching, provenance: provenance)),
            serverURL: { ReviewFixtures.origin }
        )
        pairing.bindSessionStore(session)
        pairing.setServerFeatures(features, capabilities: ReviewFixtures.capabilities(matching: matching))
        return APIClient(transport: transport, receiptPairing: pairing, sessionStore: session,
                         receiptReviewEnabled: enabled)
    }

    private func pickerStore(
        searchResponses: [(Int, Data)]
    ) async throws -> (ReceiptReviewStore, ReviewTransport) {
        let list = try ReviewFixtures.data(["receipts": [ReviewFixtures.summaryObject()], "next_cursor": NSNull()])
        let detail = try ReviewFixtures.data(["receipt": ReviewFixtures.detailObject()])
        let transport = ReviewTransport([(200, list), (200, detail)] + searchResponses)
        var features = ReviewFixtures.features
        features.receiptDeviceTransactionSearch = true
        features.receiptDeviceTransactionPickerV2 = true
        let store = ReceiptReviewStore(
            api: try client(transport, features: features), scope: ReviewFixtures.scope,
            allowsTransactionSearch: { true }, allowsTransactionPickerV2: { true }, transactionSearchDebounce: .zero
        )
        await store.load()
        await store.select(try XCTUnwrap(store.receipts.first))
        return (store, transport)
    }

    func testGroupDenialsDoNotRetryWithSessionCredentials() async throws {
        var features = ReviewFixtures.features
        features.receiptDeviceGroupDetail = true
        let denials: [(Int, String, ReceiptError)] = [
            (401, "auth_required", .api(.unauthorized)),
            (401, "device_token_revoked", .revokedDeviceToken),
            (403, "budget_forbidden", .forbidden),
        ]
        for (status, code, error) in denials {
            let transport = ReviewTransport([(status, try ReviewFixtures.data(["error": code]))])
            let api = try client(transport, features: features)
            do {
                _ = try await api.receiptGroupDetail(id: ReceiptDeviceGroupFixture.id, scope: ReviewFixtures.scope)
                XCTFail("Expected HTTP \(status) to deny the receipt group")
            } catch let returned as ReceiptError {
                XCTAssertEqual(returned, error)
            }
            let calls = await transport.requests
            XCTAssertEqual(calls.count, 1)
            let request = try XCTUnwrap(calls.first?.request)
            XCTAssertEqual(request.path, "/api/budget/receipts/device-token/group-detail?group_id=\(ReceiptDeviceGroupFixture.id)")
            XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
            XCTAssertNil(request.headerFields[.cookie])
        }
    }

    func testListAndDetailUseOnlyDeviceBearerAndDeployedFilters() async throws {
        let listTransport = CapturingTransport(status: 200, body: String(decoding: try ReviewFixtures.data([
            "receipts": [ReviewFixtures.summaryObject(hints: true)], "next_cursor": NSNull(),
        ]), as: UTF8.self))
        let api = try client(listTransport)
        let page = try await api.listReviewReceipts(cursor: nil, firstPageFilter: .needsAction, scope: ReviewFixtures.scope)
        XCTAssertEqual(page.receipts.first?.payeeHost, "hestia.example")
        var sent = try XCTUnwrap(listTransport.last)
        XCTAssertEqual(sent.request.method, .post)
        XCTAssertEqual(sent.request.path, "/api/budget/receipts/list")
        XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(sent.request.headerFields[.cookie])
        XCTAssertEqual(sent.request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.65.0")
        let listBody = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        XCTAssertEqual(listBody["statuses"] as? [String], ["imported", "needs_review", "draft"])
        XCTAssertNil(listBody["status"])
        XCTAssertEqual(listBody["evidence"] as? String, "exclude")
        XCTAssertEqual(listBody["limit"] as? Int, 200)

        let detailTransport = CapturingTransport(status: 200, body: String(decoding: try ReviewFixtures.data([
            "receipt": ReviewFixtures.detailObject(), "candidates": [ReviewFixtures.candidateObject(strength: "id")],
        ]), as: UTF8.self))
        let detailAPI = try client(detailTransport)
        let detail = try await detailAPI.receiptDetail(id: ReviewFixtures.ids[0], scope: ReviewFixtures.scope, contract: .fx)
        XCTAssertEqual(detail.candidates?.first?.matchStrength, .id)
        sent = try XCTUnwrap(detailTransport.last)
        XCTAssertEqual(sent.request.method, .get)
        XCTAssertEqual(sent.request.path, "/api/budget/receipts/detail?receipt_id=\(ReviewFixtures.ids[0])")
        XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(sent.request.headerFields[.cookie])
        XCTAssertEqual(sent.request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.70.0")
    }

    func testFXDetailAndConfirmUseTheCandidateTokenAndDecodeTheAcceptedLink() async throws {
        let fx: [String: Any] = [
            "source": "nbp", "receipt_amount": "12.34", "receipt_currency": "EUR",
            "booked_amount": "52.57", "booked_currency": "PLN", "implied_rate": "4.26",
            "quote": [
                "rate": "4.2531", "unit_currency": "EUR", "publication_date": "2026-11-20",
                "table_number": "225/A/NBP/2026", "estimated_amount": "52.48", "difference": "0.09",
            ],
            "stated_rate": NSNull(), "explicit_fee": NSNull(), "conflicting": false,
        ]
        var candidateObject = ReviewFixtures.candidateObject(strength: "medium")
        candidateObject["amount"] = "52.57"
        candidateObject["fx"] = fx
        var receipt = ReviewFixtures.detailObject()
        receipt["currency"] = "EUR"
        let preview = try ReviewFixtures.data(["receipt": receipt, "candidates": [candidateObject]])
        receipt["status"] = "confirmed"
        receipt["linked"] = true
        receipt["fx_link"] = fx
        let confirm = try ReviewFixtures.data(["ok": true, "receipt": receipt])
        let transport = ReviewTransport([(200, preview), (200, confirm)])
        let api = try client(transport)

        let detail = try await api.receiptDetail(id: ReviewFixtures.ids[0], scope: ReviewFixtures.scope, contract: .fx)
        let candidate = try XCTUnwrap(detail.candidates?.first)
        let fxDetails = try XCTUnwrap(candidate.fx)
        XCTAssertEqual(candidate.matchStrength, .medium)
        XCTAssertEqual(fxDetails.source, .nbp)
        XCTAssertEqual(fxDetails.receiptCurrency, "EUR")
        XCTAssertEqual(fxDetails.bookedAmount, "52.57")
        XCTAssertEqual(fxDetails.quote?.rate, "4.2531")
        XCTAssertEqual(fxDetails.quote?.publicationDate, "2026-11-20")

        let request = ReceiptConfirmRequest(
            currency: "EUR", expectedVersion: 1,
            link: .init(accountId: candidate.accountId, candidateToken: candidate.candidateToken,
                        entryReference: candidate.entryReference),
            paymentMethod: .card, receiptDate: "2026-11-22", receiptId: ReviewFixtures.ids[0],
            receiptKind: .purchase, totalAmount: "12.34"
        )
        let saved = try await api.confirmImportedReceipt(request, scope: ReviewFixtures.scope, contract: .fx)
        XCTAssertEqual(saved.fxLink, fxDetails)
        let requests = await transport.requests
        let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
        XCTAssertEqual(requests.map { $0.request.headerFields[contractHeader] }, ["0.70.0", "0.70.0"])
        for sent in requests {
            XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
            XCTAssertNil(sent.request.headerFields[.cookie])
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(requests.last).body) as? [String: Any])
        XCTAssertEqual(body["link"] as? [String: String], [
            "account_id": candidate.accountId, "entry_reference": candidate.entryReference,
            "candidate_token": candidate.candidateToken,
        ])
    }

    func testOldServerRejectsFXContractAndAcceptsLegacyDetail() async throws {
        let versionError = try ReviewFixtures.data(["error": "budget_receipt_contract_version_invalid"])
        let detail = try ReviewFixtures.data(["receipt": ReviewFixtures.detailObject()])
        let transport = ReviewTransport([(400, versionError), (200, detail)])
        let api = try client(transport)
        do {
            _ = try await api.receiptDetail(id: ReviewFixtures.ids[0], scope: ReviewFixtures.scope, contract: .fx)
            XCTFail("Expected the old server to reject the FX contract")
        } catch let error as ReceiptError {
            XCTAssertEqual(error, .unsupportedContractVersion)
        }
        let result = try await api.receiptDetail(id: ReviewFixtures.ids[0], scope: ReviewFixtures.scope, contract: .legacy)
        XCTAssertNil(result.receipt.fxLink)
        let requests = await transport.requests
        let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
        XCTAssertEqual(requests.map { $0.request.headerFields[contractHeader] }, ["0.70.0", "0.60.0"])
    }

    func testPickerRollbackRestartsPaginationAndKeepsUsingTheLegacyContract() async throws {
        func transaction(_ id: String) -> BudgetReceiptTransactionSearchItemWire {
            .init(id: id, amount: "12.34", currency: "PLN", accountLabel: "Test account")
        }
        func page(_ item: BudgetReceiptTransactionSearchItemWire, cursor: String? = nil) throws -> Data {
            try JSONEncoder().encode(BudgetReceiptTransactionSearchResultWire(items: [item], nextCursor: cursor))
        }
        let versionError = try ReviewFixtures.data(["error": "budget_receipt_contract_version_invalid"])
        let v2First = transaction("v2-first")
        let v2Second = transaction("v2-second")
        let legacyFirst = transaction("legacy-first")
        let legacySecond = transaction("legacy-second")
        let (store, transport) = try await pickerStore(searchResponses: [
            (200, page(v2First, cursor: "shared")), (200, page(v2Second, cursor: "v2-next")), (400, versionError),
            (200, page(legacyFirst, cursor: "shared")), (200, page(legacySecond)), (200, page(legacyFirst)),
        ])

        await store.searchTransactions("Shop", sort: .amount, includeLinked: true)
        await store.loadMoreTransactions()
        XCTAssertEqual(store.transactionSearchState, .results([v2First, v2Second]))
        await store.loadMoreTransactions()
        XCTAssertFalse(store.canUseTransactionPickerV2)
        XCTAssertTrue(store.hasTransactionPickerV2Access)
        XCTAssertEqual(store.transactionSearchState, .results([legacyFirst]))
        XCTAssertTrue(store.canConfirmTransaction(legacyFirst))
        XCTAssertTrue(store.canLoadMoreTransactions)

        await store.loadMoreTransactions()
        XCTAssertEqual(store.transactionSearchState, .results([legacyFirst, legacySecond]))
        await store.searchTransactions("Shop", sort: .amount, includeLinked: true)
        XCTAssertEqual(store.transactionSearchState, .results([legacyFirst]))

        let searches = await transport.requests.dropFirst(2)
        let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
        XCTAssertEqual(searches.map { $0.request.headerFields[contractHeader] }, [
            "0.76.0", "0.76.0", "0.76.0", "0.71.0", "0.71.0", "0.71.0",
        ])
        let bodies = try searches.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any]) }
        XCTAssertEqual(bodies.map { $0["query"] as? String }, Array(repeating: "Shop", count: 6))
        XCTAssertEqual(bodies.map { $0["sort"] as? String }, ["amount", "amount", "amount", nil, nil, nil])
        XCTAssertEqual(bodies.map { $0["include_linked"] as? Bool }, [true, true, true, nil, nil, nil])
        XCTAssertEqual(bodies.map { $0["cursor"] as? String }, [nil, "shared", "v2-next", nil, "shared", nil])
    }

    func testPickerRollbackDoesNotRetryASecondContractVersionError() async throws {
        let versionError = try ReviewFixtures.data(["error": "budget_receipt_contract_version_invalid"])
        let (store, transport) = try await pickerStore(searchResponses: [(400, versionError), (400, versionError)])

        await store.searchTransactions("Shop", sort: .amount, includeLinked: true)
        XCTAssertEqual(store.transactionSearchState, .failed(.unsupportedContractVersion))
        XCTAssertFalse(store.canUseTransactionPickerV2)
        XCTAssertFalse(store.canLoadMoreTransactions)
        XCTAssertNil(store.failure)

        let searches = await transport.requests.dropFirst(2)
        let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
        XCTAssertEqual(searches.map { $0.request.headerFields[contractHeader] }, ["0.76.0", "0.71.0"])
    }

    func testListPaginatesWithFilterThatIssuedEachCursor() async throws {
        let expectedCursors: [String?] = [nil, "page-two", "page-three"]
        let responseCursors: [Any] = ["page-two", "page-three", NSNull()]
        for olderServer in [false, true] {
            var responses: [(Int, Data)] = []
            if olderServer {
                responses.append((400, Data(#"{"ok":false,"error":"budget_receipt_contract_version_invalid"}"#.utf8)))
            }
            for (index, cursor) in responseCursors.enumerated() {
                responses.append((200, try ReviewFixtures.data([
                    "receipts": [ReviewFixtures.summaryObject(index)], "next_cursor": cursor,
                ])))
            }
            let transport = ReviewTransport(responses)
            let api = try client(transport)
            let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope)
            await store.load()
            XCTAssertNil(store.failure)
            XCTAssertEqual(store.receipts.map(\.receiptId), Array(ReviewFixtures.ids.prefix(3)))

            let requests = await transport.requests
            XCTAssertEqual(requests.count, responses.count)
            let cursors = olderServer ? [nil] + expectedCursors : expectedCursors
            for (index, sent) in requests.prefix(cursors.count).enumerated() {
                let legacyRequest = olderServer && index > 0
                XCTAssertEqual(sent.request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!],
                               legacyRequest ? "0.60.0" : "0.65.0")
                XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
                XCTAssertNil(sent.request.headerFields[.cookie])
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
                XCTAssertEqual(body["cursor"] as? String, cursors[index])
                if legacyRequest {
                    XCTAssertNil(body["statuses"])
                    XCTAssertEqual(body["status"] as? String, "imported")
                } else {
                    XCTAssertNil(body["status"])
                    XCTAssertEqual(body["statuses"] as? [String], ["imported", "needs_review", "draft"])
                }
            }
        }
    }

    func testListDoesNotRetryUnrelatedErrorsOrSwitchFilterMidPagination() async throws {
        for (status, code, onNextPage, expected) in [
            (400, "budget_receipt_invalid_request", false, ReceiptError.rejected("budget_receipt_invalid_request")),
            (403, "budget_receipt_contract_version_invalid", false, .forbidden),
            (409, "budget_receipt_contract_version_invalid", false, .rejected("budget_receipt_contract_version_invalid")),
            (400, "budget_receipt_contract_version_invalid", true, .unsupportedContractVersion),
        ] {
            var responses: [(Int, Data)] = []
            if onNextPage {
                responses.append((200, try ReviewFixtures.data(["receipts": [], "next_cursor": "next"])))
            }
            responses.append((status, try ReviewFixtures.data(["error": ["code": code]])))
            let transport = ReviewTransport(responses)
            let store = ReceiptReviewStore(api: try client(transport), scope: ReviewFixtures.scope)
            await store.load()
            XCTAssertEqual(store.failure, expected)
            let requests = await transport.requests
            XCTAssertEqual(requests.count, responses.count)
        }
    }

    func testListDowngradePersistsAcrossRefreshAndResetsWithStore() async throws {
        let versionError = try ReviewFixtures.data(["error": "budget_receipt_contract_version_invalid"])
        let list = try ReviewFixtures.data(["receipts": [ReviewFixtures.summaryObject()], "next_cursor": NSNull()])
        let transport = ReviewTransport([(400, versionError), (503, Data()), (200, list), (200, list)])
        let api = try client(transport)
        let store = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope)
        await store.load()
        XCTAssertEqual(store.failure, .unavailable)

        await store.load()
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.receipts.map(\.receiptId), [ReviewFixtures.ids[0]])
        store.clear()
        await store.load()
        XCTAssertTrue(store.isCleared)

        let newStore = ReceiptReviewStore(api: api, scope: ReviewFixtures.scope)
        await newStore.load()
        XCTAssertNil(newStore.failure)
        XCTAssertEqual(newStore.receipts.map(\.receiptId), [ReviewFixtures.ids[0]])

        let requests = await transport.requests
        let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
        XCTAssertEqual(requests.map { $0.request.headerFields[contractHeader] }, ["0.65.0", "0.60.0", "0.60.0", "0.65.0"])
        let filters = try requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any]) }
        XCTAssertEqual(filters.map { $0["status"] as? String }, [nil, "imported", "imported", nil])
        XCTAssertEqual(filters.map { $0["statuses"] as? [String] }, [
            ["imported", "needs_review", "draft"], nil, nil, ["imported", "needs_review", "draft"],
        ])
    }

    func testOldServerDowngradesDetailAndConfirmIndependentlyOfList() async throws {
        let list = try ReviewFixtures.data(["receipts": [ReviewFixtures.summaryObject()], "next_cursor": NSNull()])
        let detail = try ReviewFixtures.data(["receipt": ReviewFixtures.detailObject()])
        var confirmedReceipt = ReviewFixtures.detailObject()
        confirmedReceipt["status"] = "confirmed"
        let confirmed = try ReviewFixtures.data(["ok": true, "receipt": confirmedReceipt])
        let versionError = try ReviewFixtures.data(["error": "budget_receipt_contract_version_invalid"])
        for olderServer in [false, true] {
            var responses: [(Int, Data)] = [(200, list), (200, detail), (200, confirmed)]
            if olderServer {
                responses.insert((400, versionError), at: 0)
                responses.insert((400, versionError), at: 2)
            }
            let transport = ReviewTransport(responses)
            let store = ReceiptReviewStore(api: try client(transport), scope: ReviewFixtures.scope)
            await store.load()
            await store.select(try XCTUnwrap(store.receipts.first))
            await store.confirmSelected()
            XCTAssertEqual(store.confirmedReceiptID, ReviewFixtures.ids[0])
            XCTAssertNil(store.failure)

            let requests = await transport.requests
            let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
            XCTAssertEqual(requests.map { $0.request.headerFields[contractHeader] }, olderServer
                ? ["0.65.0", "0.60.0", "0.70.0", "0.60.0", "0.60.0"]
                : ["0.65.0", "0.70.0", "0.70.0"])
            XCTAssertEqual(requests.suffix(2).map { $0.request.path }, [
                "/api/budget/receipts/detail?receipt_id=\(ReviewFixtures.ids[0])", "/api/budget/receipts/confirm",
            ])
        }
    }

    func testSingleConfirmWireHasAdjustmentWithLinkOrOmitsLinesWithExplicitUnlink() async throws {
        for linked in [true, false] {
            var receiptObject = ReviewFixtures.detailObject()
            receiptObject["status"] = "confirmed"
            let transport = CapturingTransport(status: 200, body: String(decoding: try ReviewFixtures.data([
                "ok": true, "receipt": receiptObject,
            ]), as: UTF8.self))
            let api = try client(transport)
            var detail = ReviewFixtures.detail(version: 4)
            if linked { detail.summary.totalAmount = "15" }
            let candidate = ReviewFixtures.candidate()
            var form = ReceiptForm(draft: detail, candidates: [candidate])
            if !linked { form.candidate = nil }
            var request = try XCTUnwrap(form.request(
                receiptID: detail.summary.receiptId, version: detail.summary.version, candidates: [candidate]
            ))
            request.rawShopName = nil

            _ = try await api.confirmImportedReceipt(request, scope: ReviewFixtures.scope, contract: .fx)

            let sent = try XCTUnwrap(transport.last)
            XCTAssertEqual(sent.request.path, "/api/budget/receipts/confirm")
            XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
            XCTAssertNil(sent.request.headerFields[.cookie])
            XCTAssertEqual(sent.request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.70.0")
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? NSDictionary)
            var expected: [String: Any] = [
                "receipt_id": ReviewFixtures.ids[0], "expected_version": 4, "receipt_kind": "purchase",
                "receipt_date": "2026-11-22", "receipt_time": NSNull(), "currency": "PLN",
                "total_amount": "12.34", "payment_method": "card", "link": NSNull(),
            ]
            if linked {
                expected["total_amount"] = "15"
                expected["link"] = [
                    "account_id": "account", "entry_reference": "entry-0", "candidate_token": "candidate-0",
                ]
                let lines: [[String: Any]] = [
                    [
                        "line_kind": "item", "raw_name": "Item", "ptu_code": NSNull(), "quantity": "1",
                        "raw_unit": NSNull(), "unit_price_raw": "12.34", "gross_line_total": "12.34",
                        "discount_amount": "0", "net_line_total": "12.34",
                    ],
                    [
                        "line_kind": "item", "raw_name": "Pozostałe / nierozpoznane pozycje", "ptu_code": NSNull(),
                        "quantity": "1", "raw_unit": NSNull(), "unit_price_raw": NSNull(),
                        "gross_line_total": "2.66", "discount_amount": "0", "net_line_total": "2.66",
                    ],
                ]
                expected["lines"] = lines
            }
            XCTAssertEqual(object, expected as NSDictionary)
        }
    }

    func testLinkedConfirmWithoutMatchPermissionSendsNothing() async throws {
        let transport = CapturingTransport(status: 200, body: "{}")
        let api = try client(transport, matching: false)
        let detail = ReviewFixtures.detail()
        let candidate = ReviewFixtures.candidate()
        let request = try XCTUnwrap(ReceiptForm(draft: detail, candidates: [candidate]).request(
            receiptID: detail.summary.receiptId, version: 1, candidates: [candidate]
        ))
        do {
            _ = try await api.confirmImportedReceipt(request, scope: ReviewFixtures.scope, contract: .fx)
            XCTFail("Expected matching denial")
        } catch is CancellationError {}
        XCTAssertNil(transport.last)
    }

    func testFlagOffAndNonExchangedTokenSendZeroRequests() async throws {
        let detail = ReviewFixtures.detail()
        let form = ReceiptForm(draft: detail, candidates: [])
        let request = try XCTUnwrap(form.request(receiptID: detail.summary.receiptId, version: 1, candidates: []))
        for provenance in [DeviceTokenProvenance.exchanged, .legacyPasswordLogin] {
            let transport = CapturingTransport(status: 200, body: "{}")
            let enabled = provenance == .exchanged ? false : true
            let api = try client(transport, enabled: { enabled }, provenance: provenance)
            for call in [
                { _ = try await api.listReviewReceipts(cursor: nil, firstPageFilter: .needsAction, scope: ReviewFixtures.scope) },
                { _ = try await api.receiptDetail(id: detail.summary.receiptId, scope: ReviewFixtures.scope, contract: .fx) },
                { _ = try await api.confirmImportedReceipt(request, scope: ReviewFixtures.scope, contract: .fx) },
            ] {
                do { try await call(); XCTFail("Expected the request to be blocked") } catch {}
            }
            XCTAssertNil(transport.last)
        }
    }

    func testReceiptReviewMiddlewareSendsNothingWhenFlagIsOff() async throws {
        let sessionStore = try testCredentialSessionStore(origin: ReviewFixtures.origin, token: "session-token")
        let pairing = ReceiptPairing(
            store: MemoryDeviceTokenStore(ReviewFixtures.device()),
            serverURL: { ReviewFixtures.origin }
        )
        pairing.bindSessionStore(sessionStore)
        pairing.setServerFeatures(ReviewFixtures.features, capabilities: ReviewFixtures.capabilities())
        let session = sessionStore.currentSnapshot()
        XCTAssertNotNil(pairing.receiptReviewCredential(
            for: ReviewFixtures.origin, session: session, enabled: true
        ))

        let operations = [
            (Operations.ListBudgetReceipts.id, "/api/budget/receipts/list"),
            (Operations.GetBudgetReceiptDetail.id, "/api/budget/receipts/detail"),
            (Operations.ConfirmBudgetReceipt.id, "/api/budget/receipts/confirm"),
        ]
        let enabled = BearerAuthMiddleware(
            session: session, receiptPairing: pairing, receiptScope: ReviewFixtures.scope,
            receiptReviewEnabled: { true }, reviewScoped: true, reviewListFilter: .needsAction
        )
        let enabledTransport = CapturingTransport(status: 200, body: "{}")
        let list = operations[0]
        let listRequest = HTTPRequest(method: .post, scheme: ReviewFixtures.origin.scheme,
                                      authority: ReviewFixtures.origin.host, path: list.1)
        _ = try await enabled.intercept(listRequest, body: nil, baseURL: ReviewFixtures.origin, operationID: list.0) {
            request, body, url in
            try await enabledTransport.send(request, body: body, baseURL: url, operationID: list.0)
        }
        XCTAssertNotNil(enabledTransport.last)

        let disabled = BearerAuthMiddleware(
            session: session, receiptPairing: pairing, receiptScope: ReviewFixtures.scope,
            receiptReviewEnabled: { false }, reviewScoped: true, reviewListFilter: .needsAction
        )
        for (operation, path) in operations {
            let transport = CapturingTransport(status: 200, body: "{}")
            let request = HTTPRequest(method: .post, scheme: ReviewFixtures.origin.scheme,
                                      authority: ReviewFixtures.origin.host, path: path)
            do {
                _ = try await disabled.intercept(request, body: nil, baseURL: ReviewFixtures.origin, operationID: operation) {
                    request, body, url in
                    try await transport.send(request, body: body, baseURL: url, operationID: operation)
                }
                XCTFail("expected forbidden for \(operation)")
            } catch let error as ReceiptError {
                XCTAssertEqual(error, .forbidden, operation)
            }
            XCTAssertNil(transport.last, operation)
        }
    }
}
