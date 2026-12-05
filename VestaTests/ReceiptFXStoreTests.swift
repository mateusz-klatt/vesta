import Foundation
import XCTest
@testable import Vesta

private enum FXReviewFixture {
    static let origin = URL(string: "https://hestia.example")!
    static let scope = ReceiptSessionScope(
        origin: origin, actor: "u", ownerKey: String(repeating: "b", count: 43), credential: fakeDeviceToken
    )
    static let receipt = ReceiptDetail(
        summary: .init(receiptId: "00000000-0000-0000-0000-000000000001", version: 7, currency: "EUR"),
        lines: [.init()]
    )

    static func fx(source: String = "nbp", conflicting: Bool = false, quote: Bool = true) throws -> ReceiptFXWire {
        let quoteObject: Any = quote ? [
            "rate": "4.20", "unit_currency": "EUR", "publication_date": "2026-11-20",
            "table_number": "225/A/NBP/2026", "estimated_amount": "51.83", "difference": "0.17",
        ] : NSNull()
        let data = try JSONSerialization.data(withJSONObject: [
            "source": source, "receipt_amount": "12.34", "receipt_currency": "EUR",
            "booked_amount": "52.00", "booked_currency": "PLN", "implied_rate": "4.2139",
            "quote": quoteObject, "stated_rate": NSNull(), "explicit_fee": NSNull(), "conflicting": conflicting,
        ])
        return try JSONDecoder().decode(ReceiptFXWire.self, from: data)
    }

    static func candidate(_ fx: ReceiptFXWire, strength: ReceiptCandidate.MatchStrengthPayload = .medium,
                          token: String = "fx-candidate") -> ReceiptCandidate {
        .init(accountId: "account", entryReference: "entry-fx", amount: "52.00", currency: "PLN",
              matchStrength: strength, candidateToken: token, fx: fx)
    }
}

private actor FXReviewStub: ReceiptReviewAPI {
    private let rejectsFXDetail: Bool
    private let rejectsFXConfirm: Bool
    private let acceptedFX: ReceiptFXWire?
    private var holdFirstConfirm: Bool
    private var heldConfirm: CheckedContinuation<Void, Never>?
    private var candidateOffers: [ReceiptCandidate]
    private var confirmError: ReceiptError?

    private(set) var detailContracts: [ReceiptReviewContract] = []
    private(set) var confirmContracts: [ReceiptReviewContract] = []
    private(set) var confirms: [ReceiptConfirmRequest] = []
    var confirmIsWaiting: Bool { heldConfirm != nil }

    init(_ offers: [ReceiptCandidate], acceptedFX: ReceiptFXWire? = nil, rejectsFXDetail: Bool = false,
         rejectsFXConfirm: Bool = false, holdFirstConfirm: Bool = false, confirmError: ReceiptError? = nil) {
        candidateOffers = offers
        self.acceptedFX = acceptedFX
        self.rejectsFXDetail = rejectsFXDetail
        self.rejectsFXConfirm = rejectsFXConfirm
        self.holdFirstConfirm = holdFirstConfirm
        self.confirmError = confirmError
    }

    func updateOffers(_ offers: [ReceiptCandidate], confirmError: ReceiptError? = nil) {
        candidateOffers = offers
        self.confirmError = confirmError
    }

    func releaseConfirm() {
        holdFirstConfirm = false
        heldConfirm?.resume()
        heldConfirm = nil
    }

    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        .init(receipts: [FXReviewFixture.receipt.summary])
    }

    func receiptDetail(
        id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetailResult {
        detailContracts.append(contract)
        if rejectsFXDetail && contract == .fx { throw ReceiptError.unsupportedContractVersion }
        return .init(receipt: FXReviewFixture.receipt, candidates: candidateOffers)
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        confirms.append(request)
        confirmContracts.append(contract)
        if rejectsFXConfirm && contract == .fx { throw ReceiptError.unsupportedContractVersion }
        if holdFirstConfirm && confirms.count == 1 {
            await withCheckedContinuation { heldConfirm = $0 }
        }
        if let confirmError { throw confirmError }
        var saved = FXReviewFixture.receipt
        saved.summary.version += 1
        saved.summary.status = .confirmed
        saved.summary.linked = request.link != nil
        saved.fxLink = acceptedFX
        return saved
    }
}

@MainActor
final class ReceiptFXStoreTests: XCTestCase {
    func testMediumCandidateNeedsExplicitChoiceAndSuccessUsesServerFXLink() async throws {
        let offeredFX = try FXReviewFixture.fx()
        let acceptedFX = try FXReviewFixture.fx(source: "bank_original", quote: false)
        let candidate = FXReviewFixture.candidate(offeredFX)
        let api = FXReviewStub([candidate], acceptedFX: acceptedFX)
        let store = await openStore(api)

        XCTAssertEqual(store.candidates.first?.fx, offeredFX)
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()
        let implicitConfirms = await api.confirms
        XCTAssertTrue(implicitConfirms.isEmpty)

        store.selectCandidate(candidate)
        XCTAssertTrue(store.canConfirmSelected)
        await store.confirmSelected()

        let confirms = await api.confirms
        let request = try XCTUnwrap(confirms.first)
        XCTAssertEqual(confirms.count, 1)
        XCTAssertEqual(request.expectedVersion, 7)
        XCTAssertEqual(request.currency, "EUR")
        XCTAssertEqual(request.link?.candidateToken, candidate.candidateToken)
        XCTAssertEqual(request.link?.accountId, candidate.accountId)
        XCTAssertEqual(request.link?.entryReference, candidate.entryReference)
        XCTAssertEqual(store.confirmedReceiptID, FXReviewFixture.receipt.summary.receiptId)
        XCTAssertEqual(store.outcomes.first?.fxLink, acceptedFX)
    }

    func testOnlySingleStrongKnownFXCanBePreselected() throws {
        let bankFX = try FXReviewFixture.fx(source: "bank_original", quote: false)
        let confirmed = FXReviewFixture.candidate(bankFX, strength: .id)
        XCTAssertEqual(ReceiptReviewStore.preselectedCandidate(from: [confirmed]), confirmed)
        XCTAssertNil(ReceiptReviewStore.preselectedCandidate(from: [confirmed, confirmed]))
        let future = FXReviewFixture.candidate(try FXReviewFixture.fx(source: "future_source"), strength: .id)
        XCTAssertNil(ReceiptReviewStore.preselectedCandidate(from: [future]))
        let unknownStrength = FXReviewFixture.candidate(bankFX, strength: .unknown)
        XCTAssertNil(ReceiptReviewStore.preselectedCandidate(from: [unknownStrength]))
    }

    func testMatchingAccessAndConflictKeepFXOutOfConfirmation() async throws {
        let candidate = FXReviewFixture.candidate(try FXReviewFixture.fx())
        let conflict = FXReviewFixture.candidate(try FXReviewFixture.fx(conflicting: true), strength: .ambiguous)
        let roundUp = ReceiptCandidate(accountId: "account", entryReference: "entry-round-up",
                                       matchStrength: .strong, matchRule: .roundedUp)
        let api = FXReviewStub([candidate, conflict, roundUp])
        let denied = await openStore(api, allowsMatching: { false })
        XCTAssertTrue(denied.candidates.isEmpty)
        XCTAssertFalse(denied.canSelectCandidate(candidate))

        let store = await openStore(api)
        XCTAssertEqual(store.candidates, [candidate, conflict])
        XCTAssertTrue(store.canSelectCandidate(candidate))
        XCTAssertFalse(store.canSelectCandidate(conflict))
        store.selectCandidate(conflict)
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()
        let confirms = await api.confirms
        XCTAssertTrue(confirms.isEmpty)
    }

    func testSoleConflictingFXCandidateIsShownButNeverPreselected() async throws {
        let conflict = FXReviewFixture.candidate(try FXReviewFixture.fx(conflicting: true), strength: .id)
        let store = await openStore(FXReviewStub([conflict]))
        XCTAssertEqual(store.candidates, [conflict])
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canSelectCandidate(conflict))
    }

    func testDetailDowngradePersistsAcrossRefreshAndConfirmAndResetsForNewStore() async throws {
        let api = FXReviewStub([FXReviewFixture.candidate(try FXReviewFixture.fx())], rejectsFXDetail: true)
        let store = await openStore(api)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertNil(store.failure)
        await store.load()
        await store.select(FXReviewFixture.receipt.summary)
        await store.confirmSelected()
        XCTAssertEqual(store.outcomes.first?.status, .confirmed)

        store.clear()
        _ = await openStore(api)
        let detailContracts = await api.detailContracts
        let confirmContracts = await api.confirmContracts
        XCTAssertEqual(detailContracts, [.fx, .legacy, .legacy, .fx, .legacy])
        XCTAssertEqual(confirmContracts, [.legacy])
    }

    func testOrdinaryConfirmDowngradeRetriesExactRequestAndAppliesToDetail() async {
        let api = FXReviewStub([], rejectsFXConfirm: true)
        let store = await openStore(api)
        await store.confirmSelected()
        XCTAssertEqual(store.outcomes.first?.status, .confirmed)

        await store.load()
        await store.select(FXReviewFixture.receipt.summary)
        let detailContracts = await api.detailContracts
        let confirmContracts = await api.confirmContracts
        let confirms = await api.confirms
        XCTAssertEqual(detailContracts, [.fx, .legacy])
        XCTAssertEqual(confirmContracts, [.fx, .legacy])
        XCTAssertEqual(confirms.count, 2)
        XCTAssertEqual(confirms.first, confirms.last)
    }

    func testFXVersionRejectionDiscardsChoiceWithoutReplayingTheToken() async throws {
        let candidate = FXReviewFixture.candidate(try FXReviewFixture.fx())
        let api = FXReviewStub([candidate], rejectsFXConfirm: true)
        let store = await openStore(api)
        store.selectCandidate(candidate)
        await store.confirmSelected()

        XCTAssertEqual(store.failure, .staleCandidate)
        XCTAssertNil(store.selectedCandidate)
        XCTAssertFalse(store.canSelectCandidate(candidate))
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()

        let rejectedContracts = await api.confirmContracts
        XCTAssertEqual(rejectedContracts, [.fx])
        store.selectCandidate(nil)
        await store.confirmSelected()
        let confirms = await api.confirms
        let confirmContracts = await api.confirmContracts
        XCTAssertEqual(confirmContracts, [.fx, .legacy])
        XCTAssertNil(confirms.last?.link)
        XCTAssertNil(store.failure)
    }

    func testStaleCandidateCannotBeResubmittedUntilDetailReload() async throws {
        let fx = try FXReviewFixture.fx()
        let original = FXReviewFixture.candidate(fx)
        let refreshed = FXReviewFixture.candidate(fx, token: "refreshed-fx-candidate")
        let api = FXReviewStub([original], acceptedFX: fx, confirmError: .staleCandidate)
        let store = await openStore(api)
        store.selectCandidate(original)
        await store.confirmSelected()

        XCTAssertEqual(store.failure, .staleCandidate)
        XCTAssertEqual(store.outcomes.first?.code, "budget_receipt_stale_source")
        XCTAssertNil(store.outcomes.first?.fxLink)
        XCTAssertEqual(store.detail?.summary, FXReviewFixture.receipt.summary)
        XCTAssertFalse(store.canSelectCandidate(original))
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()
        let staleConfirms = await api.confirms
        XCTAssertEqual(staleConfirms.count, 1)

        await api.updateOffers([refreshed])
        await store.select(FXReviewFixture.receipt.summary)
        XCTAssertFalse(store.canSelectCandidate(original))
        XCTAssertTrue(store.canSelectCandidate(refreshed))
        store.selectCandidate(refreshed)
        await store.confirmSelected()
        let confirms = await api.confirms
        XCTAssertEqual(confirms.map { $0.link?.candidateToken }, [original.candidateToken, refreshed.candidateToken])
        XCTAssertEqual(store.outcomes.first?.fxLink, fx)
    }

    func testOtherFXConfirmErrorsDoNotRetryOrPublishSuccess() async throws {
        let candidate = FXReviewFixture.candidate(try FXReviewFixture.fx())
        for error in [ReceiptError.rejected("budget_receipt_invalid_request"), .forbidden, .notFound] {
            let api = FXReviewStub([candidate], confirmError: error)
            let store = await openStore(api)
            store.selectCandidate(candidate)
            await store.confirmSelected()
            let contracts = await api.confirmContracts
            XCTAssertEqual(contracts, [.fx], "\(error)")
            XCTAssertEqual(store.failure, error)
            XCTAssertNil(store.confirmedReceiptID)
            XCTAssertNil(store.outcomes.first?.fxLink)
            XCTAssertEqual(store.isCleared, error == .forbidden)
        }
    }

    func testDoubleTapSendsOneFXConfirmAndClearingDropsItsLateResult() async throws {
        let fx = try FXReviewFixture.fx()
        let candidate = FXReviewFixture.candidate(fx)
        let api = FXReviewStub([candidate], acceptedFX: fx, holdFirstConfirm: true)
        let store = await openStore(api)
        store.selectCandidate(candidate)
        let confirmation = Task { await store.confirmSelected() }
        for _ in 0..<1_000 {
            if await api.confirmIsWaiting { break }
            await Task.yield()
        }
        guard await api.confirmIsWaiting else {
            await api.releaseConfirm()
            await confirmation.value
            return XCTFail("Confirmation did not reach the API")
        }

        await store.confirmSelected()
        store.clear()
        await api.releaseConfirm()
        await confirmation.value
        let confirms = await api.confirms
        XCTAssertEqual(confirms.count, 1)
        XCTAssertNil(store.confirmedReceiptID)
        XCTAssertTrue(store.outcomes.isEmpty)
    }

    private func openStore(
        _ api: FXReviewStub, allowsMatching: @escaping @MainActor () -> Bool = { true }
    ) async -> ReceiptReviewStore {
        let store = ReceiptReviewStore(api: api, scope: FXReviewFixture.scope, allowsMatching: allowsMatching)
        await store.load()
        await store.select(FXReviewFixture.receipt.summary)
        return store
    }
}
