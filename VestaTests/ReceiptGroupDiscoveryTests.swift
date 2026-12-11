import Foundation
import XCTest
@testable import Vesta

private actor ConfirmedGroupDiscoveryAPI: ReceiptReviewAPI {
    enum Scenario {
        case success, heldFirstPage, heldLaterPageFailure(ReceiptError)
    }

    static let imported = ReceiptReviewSummary(receiptId: "fixture-imported")
    static let ungrouped = ReceiptReviewSummary(receiptId: "fixture-ungrouped", status: .confirmed, linked: true)
    static let member = ReceiptReviewSummary(
        receiptId: ReceiptDeviceGroupFixture.purchase, rawShopName: "Fixture shop", status: .confirmed, linked: true,
        linkedAccountId: "fixture-account", linkedEntryRef: "fixture-reference",
        linkGroup: ReceiptDeviceGroupFixture.reference
    )

    private(set) var listCalls: [String] = []
    private var heldPage: CheckedContinuation<Void, Never>?
    private let scenario: Scenario
    private var groupDetailError: ReceiptError?
    private var firstPageOverride: ReceiptReviewPage?
    private var nextPageOverride: ReceiptReviewPage?

    init(_ scenario: Scenario = .success) { self.scenario = scenario }

    var isHoldingPage: Bool { heldPage != nil }

    func releasePage() {
        heldPage?.resume()
        heldPage = nil
    }

    func failGroupDetail(with error: ReceiptError) { groupDetailError = error }
    func setFirstPage(_ page: ReceiptReviewPage?) { firstPageOverride = page }
    func setNextPage(_ page: ReceiptReviewPage) { nextPageOverride = page }

    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        guard firstPageFilter == .confirmedGroups else {
            listCalls.append("ordinary")
            return ReceiptReviewPage(receipts: [Self.imported])
        }
        listCalls.append(cursor?.value ?? "confirmed")
        let next = ReceiptReviewCursor(value: "group-page", filter: .confirmedGroups)
        if cursor == nil {
            if let firstPageOverride { return firstPageOverride }
            switch scenario {
            case .success:
                return ReceiptReviewPage(receipts: [Self.ungrouped], nextCursor: next)
            case .heldFirstPage:
                try await holdPage()
                return ReceiptReviewPage(receipts: [Self.member], nextCursor: next)
            case .heldLaterPageFailure:
                return ReceiptReviewPage(receipts: [Self.member], nextCursor: next)
            }
        }
        if case .heldLaterPageFailure(let error) = scenario {
            try await holdPage()
            if let nextPageOverride { return nextPageOverride }
            throw error
        }
        return ReceiptReviewPage(receipts: [Self.member, Self.member], nextCursor: next)
    }

    private func holdPage() async throws {
        try Task.checkCancellation()
        await withCheckedContinuation { heldPage = $0 }
    }

    func receiptDetail(id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract) async throws -> ReceiptDetailResult {
        XCTFail("Discovery should open the selected list summary")
        throw ReceiptError.notFound
    }

    func receiptGroupDetail(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail {
        XCTAssertEqual(id, ReceiptDeviceGroupFixture.id)
        if let groupDetailError { throw groupDetailError }
        return try ReceiptDeviceGroupFixture.detail()
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        XCTFail("Discovered confirmed receipts must remain read-only")
        throw ReceiptError.forbidden
    }
}

@MainActor
private final class ConfirmedGroupDiscoveryAccess {
    var advertised = true
    var reviewWasDenied = false
}

@MainActor
final class ReceiptGroupDiscoveryTests: XCTestCase {
    private var scope: ReceiptSessionScope {
        .init(origin: URL(string: "https://hestia.example")!, actor: "fixture-user",
              ownerKey: String(repeating: "b", count: 43), credential: fakeDeviceToken)
    }

    func testConfirmedGroupDiscoveryPagesOnDemandAndOpensTheReceiptReadOnly() async throws {
        let api = ConfirmedGroupDiscoveryAPI()
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })

        await store.load()
        let ordinaryCalls = await api.listCalls
        XCTAssertEqual(ordinaryCalls, ["ordinary"])
        await store.loadConfirmedGroupReceipts()
        let firstPageCalls = await api.listCalls
        XCTAssertEqual(firstPageCalls, ["ordinary", "confirmed"])
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertTrue(store.hasMoreConfirmedGroupReceipts)

        await store.loadMoreConfirmedGroupReceipts()
        await store.loadMoreConfirmedGroupReceipts()
        let allCalls = await api.listCalls
        XCTAssertEqual(allCalls, ["ordinary", "confirmed", "group-page"])
        let member = try XCTUnwrap(store.confirmedGroupReceipts.first)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [ReceiptDeviceGroupFixture.purchase])
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
        XCTAssertNil(member.linkedAccountId)
        XCTAssertNil(member.linkedEntryRef)
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)

        XCTAssertFalse(store.selectConfirmedGroupReceipt(id: ConfirmedGroupDiscoveryAPI.ungrouped.receiptId))
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.selectConfirmedGroupReceipt(id: member.receiptId))
        XCTAssertEqual(store.detail?.summary, member)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertTrue(store.canOpenReceiptGroup)
        await store.confirmSelected()
        await store.loadReceiptGroup()
        XCTAssertEqual(store.receiptGroup?.group, ReceiptDeviceGroupFixture.reference)
        store.closeReceiptGroup()
        XCTAssertEqual(store.detail?.summary, member)
        store.closeConfirmedGroupSelection(receiptID: ConfirmedGroupDiscoveryAPI.ungrouped.receiptId)
        XCTAssertEqual(store.detailID, member.receiptId)
        store.closeConfirmedGroupSelection(receiptID: member.receiptId)
        XCTAssertFalse(store.isShowingConfirmedGroupReceipt)
        XCTAssertNil(store.detailID)
        XCTAssertNil(store.detail)
        XCTAssertNil(store.receiptGroup)
        XCTAssertEqual(store.confirmedGroupReceipts, [member])
        store.closeConfirmedGroupDiscovery()
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
    }

    func testLeavingDiscoveryDiscardsAHeldPageAndItsCursor() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldFirstPage)
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        let pending = Task { await store.loadConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        store.closeConfirmedGroupDiscovery()
        await api.releasePage()
        await pending.value

        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)
        XCTAssertFalse(store.isLoadingConfirmedGroups)
    }

    func testWithdrawingDiscoveryClearsItsSelectionAndPreservesOrdinaryReview() async {
        let api = ConfirmedGroupDiscoveryAPI()
        let access = ConfirmedGroupDiscoveryAccess()
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { access.advertised })
        await store.load()
        await store.loadConfirmedGroupReceipts()
        await store.loadMoreConfirmedGroupReceipts()
        store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase)
        XCTAssertNotNil(store.detail)

        access.advertised = false
        store.updateMatchAccess()
        XCTAssertFalse(store.canDiscoverReceiptGroups)
        XCTAssertFalse(store.canOpenReceiptGroup)
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])

        access.advertised = true
        store.updateMatchAccess()
        XCTAssertTrue(store.canDiscoverReceiptGroups)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertNil(store.detail)
    }

    func testLiveLaterPageDenialClearsOnlyConfirmedGroupDiscovery() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldLaterPageFailure(.forbidden))
        let access = ConfirmedGroupDiscoveryAccess()
        let review = SessionBoundReceiptReviewAPI(
            api: api, scope: scope, isCurrent: { true }, onDenial: { _ in
                access.reviewWasDenied = true
                return true
            }, allowsGroupDetail: { access.advertised }
        )
        let store = ReceiptReviewStore(api: review, scope: scope, allowsGroupDetail: { access.advertised })
        await store.load()
        await store.loadConfirmedGroupReceipts()
        let pending = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase)
        await store.loadReceiptGroup()
        XCTAssertNotNil(store.receiptGroup)
        XCTAssertTrue(store.hasMoreConfirmedGroupReceipts)

        await api.releasePage()
        await pending.value
        await store.loadMoreConfirmedGroupReceipts()

        XCTAssertEqual(store.confirmedGroupListState, .denied(.noAccess))
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)
        XCTAssertFalse(store.isLoadingConfirmedGroups)
        XCTAssertFalse(store.isShowingConfirmedGroupReceipt)
        XCTAssertNil(store.detailID)
        XCTAssertNil(store.detail)
        XCTAssertNil(store.receiptGroup)
        XCTAssertFalse(access.reviewWasDenied)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
        let calls = await api.listCalls
        XCTAssertEqual(calls, ["ordinary", "confirmed", "group-page"])
    }

    func testReceiptsDisabledOnTheServerIsExplainedWithoutARetry() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldLaterPageFailure(.disabled))
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        await store.load()
        await store.loadConfirmedGroupReceipts()
        let pending = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .denied(.disabled))
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
    }

    func testARefusedDeviceTokenIsNotCalledMissingAccess() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldLaterPageFailure(.expiredDeviceToken))
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        await store.loadConfirmedGroupReceipts()
        let pending = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .unavailable)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
    }

    func testLiveLaterPageOutageRetainsRowsAndRetryCursor() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldLaterPageFailure(.unavailable))
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        await store.loadConfirmedGroupReceipts()
        let pending = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .paginationFailed)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [ReceiptDeviceGroupFixture.purchase])
        XCTAssertTrue(store.hasMoreConfirmedGroupReceipts)

        await api.setNextPage(ReceiptReviewPage(receipts: [ConfirmedGroupDiscoveryAPI.member]))
        let retry = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: retry)
        XCTAssertTrue(store.isLoadingConfirmedGroups)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [ReceiptDeviceGroupFixture.purchase])
        await api.releasePage()
        await retry.value
        XCTAssertEqual(store.confirmedGroupListState, .loaded)
        XCTAssertFalse(store.isLoadingConfirmedGroups)
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)
    }

    func testRefreshSupersedesHeldPaginationAndClosesItsSelection() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldLaterPageFailure(.forbidden))
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        await store.load()
        await store.loadConfirmedGroupReceipts()
        let pending = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        XCTAssertTrue(store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase))
        await store.loadReceiptGroup()
        XCTAssertNotNil(store.receiptGroup)

        var replacement = ConfirmedGroupDiscoveryAPI.member
        replacement.receiptId = ReceiptDeviceGroupFixture.refund
        await api.setFirstPage(ReceiptReviewPage(receipts: [replacement]))
        await store.loadConfirmedGroupReceipts()
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .loaded)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [replacement.receiptId])
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)
        XCTAssertFalse(store.isLoadingConfirmedGroups)
        XCTAssertFalse(store.isShowingConfirmedGroupReceipt)
        XCTAssertNil(store.detail)
        XCTAssertNil(store.receiptGroup)
        XCTAssertFalse(store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase))
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
    }

    func testCancelledInitialRefreshLeavesDiscoveryIdleAndRetryable() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldFirstPage)
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        let pending = Task { await store.loadConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        XCTAssertTrue(store.isRefreshingConfirmedGroups)
        pending.cancel()
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .idle)
        XCTAssertFalse(store.isLoadingConfirmedGroups)
        XCTAssertFalse(store.isRefreshingConfirmedGroups)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)

        let retry = Task { await store.loadConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: retry)
        await api.releasePage()
        await retry.value

        XCTAssertEqual(store.confirmedGroupListState, .loaded)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [ReceiptDeviceGroupFixture.purchase])
    }

    func testCancelledRefreshPreservesRowsAndRejectsSelectionWhileInFlight() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldFirstPage)
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        let id = ReceiptDeviceGroupFixture.purchase
        await api.setFirstPage(ReceiptReviewPage(receipts: [ConfirmedGroupDiscoveryAPI.member]))
        await store.loadConfirmedGroupReceipts()
        XCTAssertTrue(store.selectConfirmedGroupReceipt(id: id))
        await api.setFirstPage(nil)

        let pending = Task { await store.loadConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [id])
        XCTAssertFalse(store.selectConfirmedGroupReceipt(id: id))
        XCTAssertNil(store.detail)
        pending.cancel()
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .loaded)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [id])
        XCTAssertTrue(store.selectConfirmedGroupReceipt(id: id))
    }

    func testLateLaterPageDenialDoesNotClearReopenedDiscovery() async throws {
        let api = ConfirmedGroupDiscoveryAPI(.heldLaterPageFailure(.forbidden))
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        await store.loadConfirmedGroupReceipts()
        let pending = Task { await store.loadMoreConfirmedGroupReceipts() }
        try await waitForHeldPage(in: api, pending: pending)

        store.closeConfirmedGroupDiscovery()
        await store.loadConfirmedGroupReceipts()
        store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase)
        await store.loadReceiptGroup()
        await api.releasePage()
        await pending.value

        XCTAssertEqual(store.confirmedGroupListState, .loaded)
        XCTAssertEqual(store.confirmedGroupReceipts.map(\.receiptId), [ReceiptDeviceGroupFixture.purchase])
        XCTAssertTrue(store.hasMoreConfirmedGroupReceipts)
        XCTAssertEqual(store.detailID, ReceiptDeviceGroupFixture.purchase)
        XCTAssertNotNil(store.receiptGroup)
    }

    func testDiscoveredGroupDetailDenialClearsDiscoveryAndPreservesOrdinaryReview() async {
        let api = ConfirmedGroupDiscoveryAPI()
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        await store.load()
        await store.loadConfirmedGroupReceipts()
        await store.loadMoreConfirmedGroupReceipts()
        store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase)
        await store.loadReceiptGroup()
        XCTAssertNotNil(store.receiptGroup)

        await api.failGroupDetail(with: .forbidden)
        await store.loadReceiptGroup()

        XCTAssertEqual(store.confirmedGroupListState, .denied(.noAccess))
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertNil(store.detail)
        XCTAssertNil(store.receiptGroup)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
    }

    private func waitForHeldPage(in api: ConfirmedGroupDiscoveryAPI, pending: Task<Void, Never>) async throws {
        do {
            try await waitUntil("the confirmed-group page is held") { await api.isHoldingPage }
        } catch {
            pending.cancel()
            await api.releasePage()
            await pending.value
            throw error
        }
    }
}
