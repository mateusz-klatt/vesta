import Foundation
import XCTest
@testable import Vesta

private actor ConfirmedGroupDiscoveryAPI: ReceiptReviewAPI {
    static let imported = ReceiptReviewSummary(receiptId: "fixture-imported")
    static let ungrouped = ReceiptReviewSummary(receiptId: "fixture-ungrouped", status: .confirmed, linked: true)
    static let member = ReceiptReviewSummary(
        receiptId: ReceiptDeviceGroupFixture.purchase, rawShopName: "Fixture shop", status: .confirmed, linked: true,
        linkedAccountId: "fixture-account", linkedEntryRef: "fixture-reference",
        linkGroup: ReceiptDeviceGroupFixture.reference
    )

    private(set) var listCalls: [String] = []
    private var heldPage: CheckedContinuation<Void, Never>?
    private let holdsFirstPage: Bool

    init(holdsFirstPage: Bool = false) { self.holdsFirstPage = holdsFirstPage }

    var isHoldingPage: Bool { heldPage != nil }

    func releasePage() {
        heldPage?.resume()
        heldPage = nil
    }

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
            if holdsFirstPage {
                try Task.checkCancellation()
                await withCheckedContinuation { heldPage = $0 }
                return ReceiptReviewPage(receipts: [Self.member], nextCursor: next)
            }
            return ReceiptReviewPage(receipts: [Self.ungrouped], nextCursor: next)
        }
        return ReceiptReviewPage(receipts: [Self.member, Self.member], nextCursor: next)
    }

    func receiptDetail(id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract) async throws -> ReceiptDetailResult {
        XCTFail("Discovery should open the selected list summary")
        throw ReceiptError.notFound
    }

    func receiptGroupDetail(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail {
        XCTAssertEqual(id, ReceiptDeviceGroupFixture.id)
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

        store.selectConfirmedGroupReceipt(id: ConfirmedGroupDiscoveryAPI.ungrouped.receiptId)
        XCTAssertNil(store.detail)
        store.selectConfirmedGroupReceipt(id: member.receiptId)
        XCTAssertEqual(store.detail?.summary, member)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertTrue(store.canOpenReceiptGroup)
        await store.confirmSelected()
        await store.loadReceiptGroup()
        XCTAssertEqual(store.receiptGroup?.group, ReceiptDeviceGroupFixture.reference)
        store.closeReceiptGroup()
        XCTAssertEqual(store.detail?.summary, member)
        store.closeConfirmedGroupDiscovery()
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])
    }

    func testLeavingDiscoveryDiscardsAHeldPageAndItsCursor() async throws {
        let api = ConfirmedGroupDiscoveryAPI(holdsFirstPage: true)
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { true })
        let pending = Task { await store.loadConfirmedGroupReceipts() }
        do {
            try await waitUntil("the confirmed-group page is held") { await api.isHoldingPage }
        } catch {
            pending.cancel()
            await api.releasePage()
            await pending.value
            throw error
        }
        store.closeConfirmedGroupDiscovery()
        await api.releasePage()
        await pending.value

        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertFalse(store.hasMoreConfirmedGroupReceipts)
        XCTAssertFalse(store.isLoadingConfirmedGroups)
    }

    func testWithdrawingDiscoveryClearsItsSelectionAndPreservesOrdinaryReview() async {
        let api = ConfirmedGroupDiscoveryAPI()
        var advertised = true
        let store = ReceiptReviewStore(api: api, scope: scope, allowsGroupDetail: { advertised })
        await store.load()
        await store.loadConfirmedGroupReceipts()
        await store.loadMoreConfirmedGroupReceipts()
        store.selectConfirmedGroupReceipt(id: ReceiptDeviceGroupFixture.purchase)
        XCTAssertNotNil(store.detail)

        advertised = false
        store.updateMatchAccess()
        XCTAssertFalse(store.canDiscoverReceiptGroups)
        XCTAssertFalse(store.canOpenReceiptGroup)
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertEqual(store.receipts, [ConfirmedGroupDiscoveryAPI.imported])

        advertised = true
        store.updateMatchAccess()
        XCTAssertTrue(store.canDiscoverReceiptGroups)
        XCTAssertTrue(store.confirmedGroupReceipts.isEmpty)
        XCTAssertNil(store.detail)
    }
}
