import Foundation
import XCTest
@testable import Vesta

private enum EvidenceReviewFixture {
    static let origin = URL(string: "https://hestia.example")!
    static let scope = ReceiptSessionScope(
        origin: origin, actor: "owner", ownerKey: String(repeating: "b", count: 43), credential: fakeDeviceToken
    )
    static let source = ReceiptDetail(
        summary: .init(receiptId: "00000000-0000-0000-0000-000000000001", version: 7),
        lines: [.init()]
    )
    static let target = ReceiptEvidenceTarget(
        receiptId: "00000000-0000-0000-0000-000000000002", version: 3,
        rawShopName: "Sample merchant", receiptDate: "2026-11-21"
    )

    static func capabilities(matching: Bool = true, editing: Bool = true) -> Capabilities {
        .init(user: "owner", ownBudget: .init(
            permissions: permissions(matching: matching, editing: editing),
            canView: false, canUseReceipts: true, canManageDevices: true
        ))
    }

    static func device(matching: Bool = true, editing: Bool = true, owner: String = "owner") -> StoredReceiptDeviceToken {
        let issued = permissions(matching: matching, editing: editing).map(\.rawValue)
        return .init(server: origin, provenance: .exchanged, actor: "owner", owner: owner,
                     ownerKey: scope.ownerKey, issuedPermissions: issued, lastUsableCeiling: issued,
                     deviceScope: .device, credential: fakeDeviceToken)
    }

    private static func permissions(matching: Bool, editing: Bool) -> Set<Permission> {
        var permissions = ReceiptReviewGate.requiredPermissions
        if matching { permissions.insert(.budgetReceiptsMatch) }
        if !editing { permissions.remove(.budgetReceiptsEdit) }
        return permissions
    }
}

private actor EvidenceReviewStub: ReceiptReviewAPI {
    enum Call: Equatable {
        case list, detail(String, ReceiptReviewContract), evidenceDetail(String), attach, confirm(ReceiptReviewContract)
        case search
    }

    private(set) var calls: [Call] = []
    private(set) var attachments: [ReceiptEvidenceRequest] = []
    private(set) var confirmedVersions: [Int] = []
    private var didAttach = false
    private var source = EvidenceReviewFixture.source
    private var holdAttachment: Bool
    private var attachmentContinuation: CheckedContinuation<Void, Never>?
    private var holdPreview = false
    private var previewContinuation: CheckedContinuation<Void, Never>?
    private var holdOrdinary = false
    private var ordinaryContinuation: CheckedContinuation<Void, Never>?
    /// Stands in for the API boundary, which records a 0.74 429 before any screen sees it.
    private var cooldown: ReceiptEvidenceDetailCooldown?
    private let attachError: ReceiptError?
    private var previewError: ReceiptError?
    private let rejectsFXDetail: Bool
    private let sourceAfterConflict: ReceiptDetail?
    private let conflictRefreshError: ReceiptError?
    private let targetVersion: Int
    private let candidates: [ReceiptCandidate]
    private let ordinaryCandidates: [ReceiptCandidate]?
    private let targetError: ReceiptError?

    var isHoldingAttachment: Bool { attachmentContinuation != nil }
    var isHoldingPreview: Bool { previewContinuation != nil }
    var isHoldingOrdinary: Bool { ordinaryContinuation != nil }

    init(attachError: ReceiptError? = nil, previewError: ReceiptError? = nil,
         targetVersion: Int = EvidenceReviewFixture.target.version, holdAttachment: Bool = false,
         candidates: [ReceiptCandidate] = [], rejectsFXDetail: Bool = false,
         sourceAfterConflict: ReceiptDetail? = nil, conflictRefreshError: ReceiptError? = nil,
         ordinaryCandidates: [ReceiptCandidate]? = nil, targetError: ReceiptError? = nil) {
        self.attachError = attachError
        self.previewError = previewError
        self.targetVersion = targetVersion
        self.holdAttachment = holdAttachment
        self.candidates = candidates
        self.rejectsFXDetail = rejectsFXDetail
        self.sourceAfterConflict = sourceAfterConflict
        self.conflictRefreshError = conflictRefreshError
        self.ordinaryCandidates = ordinaryCandidates
        self.targetError = targetError
    }

    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        calls.append(.list)
        return .init(receipts: didAttach || source.summary.status == .confirmed ? [] : [source.summary])
    }

    func receiptDetail(
        id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetailResult {
        calls.append(.detail(id, contract))
        if id == EvidenceReviewFixture.target.receiptId {
            if let targetError { throw targetError }
            let target = EvidenceReviewFixture.target
            return .init(receipt: .init(
                summary: .init(
                    receiptId: id, version: targetVersion, receiptDate: target.receiptDate,
                    totalAmount: "42.10", currency: "PLN", status: .confirmed, linked: true
                ),
                lines: []
            ))
        }
        if holdOrdinary {
            await withCheckedContinuation { ordinaryContinuation = $0 }
        }
        if contract == .fx && rejectsFXDetail { throw ReceiptError.unsupportedContractVersion }
        if !attachments.isEmpty, let conflictRefreshError { throw conflictRefreshError }
        // Below 0.74 hestia does not let a qualifying evidence target suppress a weak or late-invoice candidate.
        return .init(receipt: source, candidates: ordinaryCandidates)
    }

    func receiptDetailForEvidence(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDetailResult {
        calls.append(.evidenceDetail(id))
        if holdPreview {
            await withCheckedContinuation { previewContinuation = $0 }
        }
        var failure = previewError
        if failure == nil, !attachments.isEmpty { failure = conflictRefreshError }
        if let failure {
            if case .rateLimited(let retryAfter) = failure { await cooldown?.record(retryAfter, for: scope, sessionCommitID: nil) }
            throw failure
        }
        return .init(receipt: source, candidates: candidates, evidenceTarget: EvidenceReviewFixture.target)
    }

    func setCooldown(_ cooldown: ReceiptEvidenceDetailCooldown) { self.cooldown = cooldown }

    func setHoldOrdinary(_ hold: Bool) { holdOrdinary = hold }

    func releaseOrdinary() {
        holdOrdinary = false
        ordinaryContinuation?.resume()
        ordinaryContinuation = nil
    }

    func setPreviewError(_ error: ReceiptError?) { previewError = error }

    func setHoldPreview(_ hold: Bool) { holdPreview = hold }

    func searchReceiptTransactions(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope: ReceiptSessionScope
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult {
        calls.append(.search)
        // The receipt left review on hestia after its detail was loaded.
        throw ReceiptError.notFound
    }

    func releasePreview() {
        holdPreview = false
        previewContinuation?.resume()
        previewContinuation = nil
    }

    func attachReceiptEvidence(_ request: ReceiptEvidenceRequest, scope: ReceiptSessionScope) async throws -> ReceiptDetail {
        calls.append(.attach)
        attachments.append(request)
        if holdAttachment {
            await withCheckedContinuation { attachmentContinuation = $0 }
        }
        if let attachError {
            if let sourceAfterConflict { source = sourceAfterConflict }
            throw attachError
        }
        didAttach = true
        var receipt = EvidenceReviewFixture.source
        receipt.summary.status = .confirmed
        receipt.summary.version += 1
        receipt.summary.evidenceForReceiptId = EvidenceReviewFixture.target.receiptId
        return receipt
    }

    func releaseAttachment() {
        holdAttachment = false
        attachmentContinuation?.resume()
        attachmentContinuation = nil
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        calls.append(.confirm(contract))
        confirmedVersions.append(request.expectedVersion)
        throw ReceiptError.versionConflict
    }
}

@MainActor
final class ReceiptEvidenceStoreTests: XCTestCase {
    @MainActor
    private final class EvidenceAccess {
        var isEnabled = true
    }

    func testGateUsesAdvertisedSupportAndOwnerScopedLiveAndIssuedGrants() async throws {
        let sourceID = EvidenceReviewFixture.source.summary.receiptId
        let targetID = EvidenceReviewFixture.target.receiptId
        let fullGrants = EvidenceReviewFixture.capabilities()
        let fullDevice = EvidenceReviewFixture.device()
        let revisions: [(Bool?, StoredReceiptDeviceToken, Capabilities, Bool)] = [
            (nil, fullDevice, fullGrants, false),
            (false, fullDevice, fullGrants, false),
            (true, EvidenceReviewFixture.device(matching: false), fullGrants, false),
            (true, EvidenceReviewFixture.device(editing: false), fullGrants, false),
            (true, fullDevice, EvidenceReviewFixture.capabilities(matching: false), false),
            (true, fullDevice, EvidenceReviewFixture.capabilities(editing: false), false),
            (true, EvidenceReviewFixture.device(owner: "another-owner"), fullGrants, false),
            (true, fullDevice, fullGrants, true),
        ]
        for (advertised, device, capabilities, allowed) in revisions {
            let baseline = ServerFeatures(authContract: 2, features: [.capabilities, .deviceExchange],
                                          qrOrigin: nil, isLegacy: false)
            var features = baseline
            if let advertised { features.receiptDeviceEvidence = advertised }
            let api = EvidenceReviewStub()
            let store = await openStore(api) {
                ReceiptReviewGate.allowsEvidence(device, features: features, capabilities: capabilities)
            }
            XCTAssertEqual(store.canAttachEvidence, allowed)
            if allowed {
                let suggestion = try XCTUnwrap(store.evidenceSuggestion)
                XCTAssertEqual(suggestion.target, EvidenceReviewFixture.target)
                XCTAssertEqual(suggestion.receiptAmount, "42.10")
                XCTAssertEqual(suggestion.receiptCurrency, "PLN")
                await store.attachEvidence(suggestion)
            } else {
                XCTAssertNil(store.evidenceSuggestion)
                await store.attachEvidence(.init(sourceReceiptID: sourceID, sourceVersion: 7,
                                                 target: EvidenceReviewFixture.target))
            }
            let calls = await api.calls
            XCTAssertEqual(calls, allowed
                           ? [.list, .evidenceDetail(sourceID), .detail(targetID, .legacy), .attach, .list]
                           : [.list, .detail(sourceID, .fx)])
        }
    }

    func testOldOrDeniedEvidencePreviewFallsBackWithoutChangingFXContract() async {
        let id = EvidenceReviewFixture.source.summary.receiptId
        for error: ReceiptError in [.unsupportedContractVersion, .forbidden] {
            let api = EvidenceReviewStub(previewError: error)
            let store = await openStore(api)
            XCTAssertNil(store.evidenceSuggestion)
            XCTAssertNil(store.failure)
            await store.select(EvidenceReviewFixture.source.summary)
            await store.confirmSelected()
            let calls = await api.calls
            let retryPreview: [EvidenceReviewStub.Call] = error == .forbidden ? [.evidenceDetail(id)] : []
            XCTAssertEqual(calls, [.list, .evidenceDetail(id), .detail(id, .fx)]
                           + retryPreview + [.detail(id, .fx), .confirm(.fx)])
        }
    }

    func testRateLimitedEvidencePreviewNeverFallsBackAndRetriesAtEvidenceContract() async {
        let source = EvidenceReviewFixture.source.summary
        let target = EvidenceReviewFixture.target
        let clock = TestClock()
        // The ordinary detail would succeed and resurface a late invoice that 0.74 suppresses.
        let api = EvidenceReviewStub(previewError: .rateLimited(retryAfter: nil), ordinaryCandidates: [Self.lateInvoice])
        let store = await openStore(api, clock: clock)
        XCTAssertEqual(store.failure, .rateLimited(retryAfter: nil))
        XCTAssertEqual(store.state, .failed)
        XCTAssertFalse(store.isDenied)
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertNil(store.evidenceSuggestion)
        let limitedCalls = await api.calls
        XCTAssertEqual(limitedCalls, [.list, .evidenceDetail(source.receiptId)])

        await api.setPreviewError(nil)
        clock.advance(by: .seconds(ReceiptRateLimit.defaultRetryAfter))
        await store.select(source)
        XCTAssertNil(store.failure)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertTrue(store.canAttachEvidence)
        XCTAssertEqual(store.evidenceSuggestion?.target, target)
        let recoveredCalls = await api.calls
        XCTAssertEqual(recoveredCalls, limitedCalls + [.evidenceDetail(source.receiptId), .detail(target.receiptId, .legacy)])
    }

    func testRetryAfterGatesEvidenceDetailUntilTheServerDeadline() async {
        let source = EvidenceReviewFixture.source.summary
        let clock = TestClock()
        let api = EvidenceReviewStub(previewError: .rateLimited(retryAfter: 30), ordinaryCandidates: [Self.lateInvoice])
        let store = await openStore(api, clock: clock)
        XCTAssertEqual(store.failure, .rateLimited(retryAfter: 30))
        await api.setPreviewError(nil)

        clock.advance(by: .seconds(29))
        await store.select(source)
        XCTAssertEqual(store.failure, .rateLimited(retryAfter: 1))
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        let gatedCalls = await api.calls
        XCTAssertEqual(gatedCalls, [.list, .evidenceDetail(source.receiptId)])

        clock.advance(by: .seconds(1))
        await store.select(source)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.detail?.summary.receiptId, source.receiptId)
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == .evidenceDetail(source.receiptId) }.count, 2)
        XCTAssertFalse(calls.contains(.detail(source.receiptId, .fx)))
    }

    func testRetryAfterOutlivesTheStoreForTheSameDeviceSessionOnly() async {
        let source = EvidenceReviewFixture.source.summary
        let clock = TestClock()
        let cooldown = ReceiptEvidenceDetailCooldown(now: { clock.now })
        let limited = EvidenceReviewStub(previewError: .rateLimited(retryAfter: 30))
        let closed = await openStore(limited, clock: clock, cooldown: cooldown)
        XCTAssertEqual(closed.failure, .rateLimited(retryAfter: 30))
        closed.clear()

        // Reopening Receipts for the same session creates a new store but keeps hestia's deadline.
        let api = EvidenceReviewStub()
        clock.advance(by: .seconds(29))
        let reopened = await openStore(api, clock: clock, cooldown: cooldown)
        XCTAssertEqual(reopened.failure, .rateLimited(retryAfter: 1))
        XCTAssertNil(reopened.detail)
        let gatedCalls = await api.calls
        XCTAssertEqual(gatedCalls, [.list])

        clock.advance(by: .seconds(1))
        await reopened.select(source)
        XCTAssertNil(reopened.failure)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list, .evidenceDetail(source.receiptId),
                               .detail(EvidenceReviewFixture.target.receiptId, .legacy)])

        // Another device session never inherits a deadline.
        let again = EvidenceReviewStub(previewError: .rateLimited(retryAfter: 30))
        _ = await openStore(again, clock: clock, cooldown: cooldown)
        let other = ReceiptSessionScope(origin: EvidenceReviewFixture.origin, actor: "owner",
                                        ownerKey: EvidenceReviewFixture.scope.ownerKey, credential: nil)
        let otherAPI = EvidenceReviewStub()
        let otherStore = await openStore(otherAPI, clock: clock, cooldown: cooldown, scope: other)
        XCTAssertNil(otherStore.failure)
        let otherCalls = await otherAPI.calls
        XCTAssertTrue(otherCalls.contains(.evidenceDetail(source.receiptId)))
    }

    func testStaleDeniedOrUnsupportedEvidenceAnswerNeverFallsBack() async throws {
        for error: ReceiptError in [.forbidden, .unsupportedContractVersion] {
            // Select: the 0.74 read is held while evidence access is withdrawn and restored.
            let source = EvidenceReviewFixture.source.summary
            let api = EvidenceReviewStub(ordinaryCandidates: [Self.lateInvoice])
            let access = EvidenceAccess()
            let store = ReceiptReviewStore(api: api, scope: EvidenceReviewFixture.scope,
                                           allowsEvidence: { access.isEnabled })
            await store.load()
            await api.setHoldPreview(true)
            let selection = Task { await store.select(source) }
            defer { Task { await api.releasePreview() } }
            try await waitUntil("the held 0.74 select") { await api.isHoldingPreview }
            access.isEnabled = false
            store.updateMatchAccess()
            access.isEnabled = true
            store.updateMatchAccess()
            await api.setPreviewError(error)
            await api.releasePreview()
            await selection.value
            XCTAssertNil(store.detail, "\(error)")
            XCTAssertTrue(store.candidates.isEmpty, "\(error)")
            let selectCalls = await api.calls
            XCTAssertEqual(selectCalls, [.list, .evidenceDetail(source.receiptId)], "\(error)")

            // Conflict refresh: the same stale answer to the 0.74 re-read.
            var updated = EvidenceReviewFixture.source
            updated.summary.version += 1
            let refreshAPI = EvidenceReviewStub(attachError: .versionConflict, sourceAfterConflict: updated,
                                                ordinaryCandidates: [Self.lateInvoice])
            let refreshAccess = EvidenceAccess()
            let refreshStore = await openStore(refreshAPI) { refreshAccess.isEnabled }
            let suggestion = try XCTUnwrap(refreshStore.evidenceSuggestion)
            await refreshAPI.setHoldPreview(true)
            let attach = Task { await refreshStore.attachEvidence(suggestion) }
            defer { Task { await refreshAPI.releasePreview() } }
            try await waitUntil("the held 0.74 conflict refresh") { await refreshAPI.isHoldingPreview }
            refreshAccess.isEnabled = false
            refreshStore.updateMatchAccess()
            refreshAccess.isEnabled = true
            refreshStore.updateMatchAccess()
            await refreshAPI.setPreviewError(error)
            await refreshAPI.releasePreview()
            await attach.value
            XCTAssertNil(refreshStore.detail, "\(error)")
            XCTAssertTrue(refreshStore.candidates.isEmpty, "\(error)")
            let refreshCalls = await refreshAPI.calls
            XCTAssertFalse(refreshCalls.contains(.detail(updated.summary.receiptId, .fx)), "\(error)")
            XCTAssertFalse(refreshCalls.contains(.detail(updated.summary.receiptId, .legacy)), "\(error)")
        }
    }

    func testEvidenceBecomingUsableDuringTheOrdinaryFallbackDropsItsCandidates() async throws {
        let source = EvidenceReviewFixture.source.summary
        let api = EvidenceReviewStub(ordinaryCandidates: [Self.lateInvoice])
        let access = EvidenceAccess()
        access.isEnabled = false
        let store = ReceiptReviewStore(api: api, scope: EvidenceReviewFixture.scope,
                                       allowsEvidence: { access.isEnabled })
        await store.load()
        await api.setHoldOrdinary(true)
        let selection = Task { await store.select(source) }
        defer { Task { await api.releaseOrdinary() } }
        try await waitUntil("the held 0.70 fallback") { await api.isHoldingOrdinary }

        // Evidence access returns while the ordinary read is suspended.
        access.isEnabled = true
        store.updateMatchAccess()
        await api.releaseOrdinary()
        await selection.value

        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.canConfirmSelected)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list, .detail(source.receiptId, .fx)])
    }

    func testReloginWithTheSameCredentialDoesNotInheritTheOldDeadline() async {
        let source = EvidenceReviewFixture.source.summary
        let clock = TestClock()
        let cooldown = ReceiptEvidenceDetailCooldown(now: { clock.now })
        let oldLogin = UUID()
        cooldown.record(30, for: EvidenceReviewFixture.scope, sessionCommitID: oldLogin)

        let api = EvidenceReviewStub()
        let relogin = await openStore(api, clock: clock, cooldown: cooldown, sessionCommitID: UUID())
        XCTAssertNil(relogin.failure)
        let calls = await api.calls
        XCTAssertTrue(calls.contains(.evidenceDetail(source.receiptId)))

        let oldAPI = EvidenceReviewStub()
        let oldStore = await openStore(oldAPI, clock: clock, cooldown: cooldown, sessionCommitID: oldLogin)
        XCTAssertEqual(oldStore.failure, .rateLimited(retryAfter: 30))
        let oldCalls = await oldAPI.calls
        XCTAssertEqual(oldCalls, [.list])
    }

    func testCooldownMapEvictsExpiredEntriesAndStaysBounded() {
        let clock = TestClock()
        let cooldown = ReceiptEvidenceDetailCooldown(now: { clock.now })
        let logins = (0...ReceiptEvidenceDetailCooldown.maximumEntries).map { _ in UUID() }
        for (offset, login) in logins.enumerated() {
            cooldown.record(TimeInterval(60 + offset), for: EvidenceReviewFixture.scope, sessionCommitID: login)
        }
        // The oldest entry made room for the ninth; the rest keep their own deadlines.
        XCTAssertNil(cooldown.remaining(for: EvidenceReviewFixture.scope, sessionCommitID: logins[0]))
        XCTAssertEqual(cooldown.remaining(for: EvidenceReviewFixture.scope, sessionCommitID: logins[1]), 61)
        XCTAssertEqual(cooldown.remaining(for: EvidenceReviewFixture.scope, sessionCommitID: logins[8]), 68)

        clock.advance(by: .seconds(61))
        XCTAssertNil(cooldown.remaining(for: EvidenceReviewFixture.scope, sessionCommitID: logins[1]))
        XCTAssertEqual(cooldown.remaining(for: EvidenceReviewFixture.scope, sessionCommitID: logins[2]), 1)
        cooldown.clear()
        XCTAssertNil(cooldown.remaining(for: EvidenceReviewFixture.scope, sessionCommitID: logins[8]))
    }

    func testPickerRereadWithEvidenceRestoredBeforeTheRequestNeverAppliesTheOrdinaryDetail() async throws {
        let source = EvidenceReviewFixture.source.summary
        let ordinary = ReceiptCandidate(accountId: "sample-account", entryReference: "sample-entry",
                                        matchStrength: .nip, candidateToken: "sample-candidate")
        // A strong candidate means no evidence suggestion is on offer, so the re-read is not target-bound.
        let api = EvidenceReviewStub(candidates: [ordinary], ordinaryCandidates: [Self.lateInvoice])
        let access = EvidenceAccess()
        let store = ReceiptReviewStore(api: api, scope: EvidenceReviewFixture.scope, allowsTransactionSearch: { true },
                                       allowsEvidence: { access.isEnabled }, transactionSearchDebounce: .zero)
        await store.load()
        await store.select(source)
        XCTAssertNil(store.evidenceSuggestion)

        // Hold the re-read's 0.74 answer so the access toggle deterministically lands before it returns.
        await api.setHoldPreview(true)
        defer { Task { await api.releasePreview() } }
        await store.searchTransactions("shop")
        try await waitUntil("the held 0.74 re-read") { await api.isHoldingPreview }
        access.isEnabled = false
        store.updateMatchAccess()
        access.isEnabled = true
        store.updateMatchAccess()
        await api.releasePreview()
        try await waitUntil("the re-read to finish") { !store.isBusy }

        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        let calls = await api.calls
        let reread = try XCTUnwrap(calls.lastIndex(of: .search)).advanced(by: 1)
        XCTAssertEqual(Array(calls[reread...]), [.evidenceDetail(source.receiptId)])
        XCTAssertFalse(calls[reread...].contains { if case .detail = $0 { true } else { false } })
    }

    func testRateLimitedTargetLookupFailsTheSuggestion() async {
        let api = EvidenceReviewStub(targetError: .rateLimited(retryAfter: nil))
        let store = await openStore(api)
        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertFalse(store.canAttachEvidence)
        XCTAssertEqual(store.evidenceState, .failed(.rateLimited(retryAfter: nil)))
        XCTAssertNotNil(store.detail)
    }

    func testUnsupportedOrdinaryContractSkipsTheLegacyReadOnceEvidenceIsUsable() async throws {
        let source = EvidenceReviewFixture.source.summary
        let api = EvidenceReviewStub(rejectsFXDetail: true, ordinaryCandidates: [Self.lateInvoice])
        let access = EvidenceAccess()
        access.isEnabled = false
        let store = ReceiptReviewStore(api: api, scope: EvidenceReviewFixture.scope,
                                       allowsEvidence: { access.isEnabled })
        await store.load()
        await api.setHoldOrdinary(true)
        let selection = Task { await store.select(source) }
        defer {
            selection.cancel()
            Task { await api.releaseOrdinary() }
        }
        try await waitUntil("the held 0.70 read") { await api.isHoldingOrdinary }

        access.isEnabled = true
        store.updateMatchAccess()
        await api.releaseOrdinary()
        await selection.value

        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list, .detail(source.receiptId, .fx)])
    }

    func testOversizedRetryAfterIsClampedForTheEvidenceDetail() async {
        let source = EvidenceReviewFixture.source.summary
        let clock = TestClock()
        let api = EvidenceReviewStub(previewError: .rateLimited(retryAfter: 3_600))
        let store = await openStore(api, clock: clock)
        await api.setPreviewError(nil)
        clock.advance(by: .seconds(ReceiptRateLimit.maximumRetryAfter - 1))
        await store.select(source)
        XCTAssertEqual(store.failure, .rateLimited(retryAfter: 1))
        clock.advance(by: .seconds(1))
        await store.select(source)
        XCTAssertNil(store.failure)
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == .evidenceDetail(source.receiptId) }.count, 2)
    }

    func testStaleRateLimitedEvidencePreviewIsDiscardedWithoutFallback() async throws {
        let source = EvidenceReviewFixture.source.summary
        let api = EvidenceReviewStub(previewError: .rateLimited(retryAfter: nil), ordinaryCandidates: [Self.lateInvoice])
        let store = ReceiptReviewStore(api: api, scope: EvidenceReviewFixture.scope, allowsEvidence: { true })
        await store.load()
        await api.setHoldPreview(true)
        let selection = Task { await store.select(source) }
        defer { Task { await api.releasePreview() } }
        try await waitUntil("the held evidence detail") { await api.isHoldingPreview }

        store.clear()
        await api.releasePreview()
        await selection.value

        XCTAssertNil(store.failure)
        XCTAssertNil(store.detail)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list, .evidenceDetail(source.receiptId)])
    }

    func testOrdinaryCandidateSuppressesEvidenceAndSkipsTargetDetail() async {
        let candidate = ReceiptCandidate(accountId: "sample-account", entryReference: "sample-entry",
                                         matchStrength: .nip, candidateToken: "sample-candidate")
        let api = EvidenceReviewStub(candidates: [candidate])
        let store = await openStore(api)
        XCTAssertEqual(store.candidates, [candidate])
        XCTAssertNil(store.evidenceSuggestion)
        let calls = await api.calls
        XCTAssertEqual(calls, [.list, .evidenceDetail(EvidenceReviewFixture.source.summary.receiptId)])
    }

    func testChangedTargetVersionSuppressesOutdatedSuggestion() async {
        let api = EvidenceReviewStub(targetVersion: EvidenceReviewFixture.target.version + 1)
        let store = await openStore(api)
        XCTAssertEqual(store.evidenceState, .failed(.staleCandidate))
        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertFalse(store.canAttachEvidence)
    }

    func testAttachSendsBothVersionsOnceAndRefreshesKeepingSuccessVisible() async throws {
        let api = EvidenceReviewStub(holdAttachment: true)
        let store = await openStore(api)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        let operation = Task { await store.attachEvidence(suggestion) }
        defer { Task { await api.releaseAttachment() } }
        try await waitUntil("the held evidence attachment") { await api.isHoldingAttachment }

        XCTAssertEqual(store.evidenceState, .attaching)
        XCTAssertFalse(store.canAttachEvidence)
        await store.attachEvidence(suggestion)
        await api.releaseAttachment()
        await operation.value
        await store.attachEvidence(suggestion)

        let attachments = await api.attachments
        XCTAssertEqual(attachments.count, 1)
        let request = try XCTUnwrap(attachments.first)
        XCTAssertEqual(request.receiptId, EvidenceReviewFixture.source.summary.receiptId)
        XCTAssertEqual(request.expectedVersion, EvidenceReviewFixture.source.summary.version)
        XCTAssertEqual(request.targetReceiptId, EvidenceReviewFixture.target.receiptId)
        XCTAssertEqual(request.targetExpectedVersion, EvidenceReviewFixture.target.version)
        XCTAssertEqual(store.evidenceState, .attached)
        XCTAssertEqual(store.detail?.summary.status, .confirmed)
        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertTrue(store.receipts.isEmpty)
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == .list }.count, 2)
    }

    func testWriteFailuresStayLocalAndRefreshTheQueue() async throws {
        for error: ReceiptError in [.rejected("validation"), .forbidden, .notFound, .staleCandidate,
                                   .versionConflict, .alreadySubmitted] {
            let api = EvidenceReviewStub(attachError: error)
            let store = await openStore(api)
            let suggestion = try XCTUnwrap(store.evidenceSuggestion)
            await store.attachEvidence(suggestion)
            await store.attachEvidence(suggestion)

            XCTAssertEqual(store.evidenceState, .failed(error))
            XCTAssertNil(store.evidenceSuggestion)
            XCTAssertFalse(store.isDenied)
            XCTAssertNil(store.failure)
            XCTAssertEqual(store.state, .loaded)
            let calls = await api.calls
            XCTAssertEqual(calls.filter { $0 == .list }.count, 2)
            XCTAssertEqual(calls.filter { $0 == .attach }.count, 1)
        }
    }

    func testAttachmentConflictReloadsSelectedDetailBeforeSave() async throws {
        var updated = EvidenceReviewFixture.source
        updated.summary.version += 1
        let api = EvidenceReviewStub(attachError: .versionConflict, sourceAfterConflict: updated)
        let store = await openStore(api)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        await store.attachEvidence(suggestion)

        XCTAssertEqual(store.evidenceState, .failed(.versionConflict))
        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertEqual(store.receipts.first?.version, updated.summary.version)
        XCTAssertEqual(store.detail?.summary.version, updated.summary.version)
        XCTAssertTrue(store.canConfirmSelected)
        let calls = await api.calls
        XCTAssertEqual(Array(calls.suffix(3)), [.attach, .list, .evidenceDetail(updated.summary.receiptId)])

        await store.confirmSelected()
        let versions = await api.confirmedVersions
        XCTAssertEqual(versions, [updated.summary.version])
    }

    func testAttachmentConflictRefreshWithKnownTargetStaysAtEvidenceContract() async throws {
        var updated = EvidenceReviewFixture.source
        updated.summary.version += 1
        let api = EvidenceReviewStub(attachError: .staleCandidate, sourceAfterConflict: updated,
                                     ordinaryCandidates: [Self.lateInvoice])
        let store = await openStore(api)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        await store.attachEvidence(suggestion)

        XCTAssertEqual(store.detail?.summary.version, updated.summary.version)
        XCTAssertTrue(store.candidates.isEmpty)
        let calls = await api.calls
        XCTAssertFalse(calls.contains(.detail(updated.summary.receiptId, .fx)))
        XCTAssertFalse(calls.contains(.detail(updated.summary.receiptId, .legacy)))
        XCTAssertEqual(Array(calls.suffix(3)), [.attach, .list, .evidenceDetail(updated.summary.receiptId)])
    }

    func testRateLimitedConflictRefreshSurfacesFailureWithoutFallback() async throws {
        let api = EvidenceReviewStub(attachError: .versionConflict, conflictRefreshError: .rateLimited(retryAfter: nil),
                                     ordinaryCandidates: [Self.lateInvoice])
        let store = await openStore(api)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        await store.attachEvidence(suggestion)

        XCTAssertEqual(store.failure, .rateLimited(retryAfter: nil))
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.canConfirmSelected)
        let calls = await api.calls
        XCTAssertEqual(Array(calls.suffix(3)), [.attach, .list,
                                                .evidenceDetail(EvidenceReviewFixture.source.summary.receiptId)])
    }

    func testEvidenceAccessChangeDuringConflictRefreshDropsTheReadWithoutFallback() async throws {
        var updated = EvidenceReviewFixture.source
        updated.summary.version += 1
        let api = EvidenceReviewStub(attachError: .versionConflict, sourceAfterConflict: updated,
                                     ordinaryCandidates: [Self.lateInvoice])
        let access = EvidenceAccess()
        let store = await openStore(api) { access.isEnabled }
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        await api.setHoldPreview(true)
        let operation = Task { await store.attachEvidence(suggestion) }
        defer { Task { await api.releasePreview() } }
        try await waitUntil("the held 0.74 conflict refresh") { await api.isHoldingPreview }

        // Evidence access moves underneath the re-read without clearing the store.
        access.isEnabled = false
        store.updateMatchAccess()
        access.isEnabled = true
        store.updateMatchAccess()
        await api.releasePreview()
        await operation.value

        XCTAssertFalse(store.isCleared)
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.canConfirmSelected)
        let calls = await api.calls
        XCTAssertFalse(calls.contains(.detail(updated.summary.receiptId, .fx)))
        XCTAssertFalse(calls.contains(.detail(updated.summary.receiptId, .legacy)))
        XCTAssertEqual(Array(calls.suffix(3)), [.attach, .list, .evidenceDetail(updated.summary.receiptId)])
    }

    func testPickerNotFoundInvalidatesDetailAndRereadsAtEvidenceContract() async throws {
        let source = EvidenceReviewFixture.source.summary
        let api = EvidenceReviewStub(ordinaryCandidates: [Self.lateInvoice])
        let store = ReceiptReviewStore(api: api, scope: EvidenceReviewFixture.scope, allowsTransactionSearch: { true },
                                       allowsEvidence: { true }, transactionSearchDebounce: .zero)
        await store.load()
        await store.select(source)
        XCTAssertTrue(store.canPickTransaction)
        XCTAssertNotNil(store.evidenceSuggestion)

        await api.setHoldPreview(true)
        defer { Task { await api.releasePreview() } }
        await store.searchTransactions("shop")
        try await waitUntil("the held 0.74 re-read") { await api.isHoldingPreview }
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.canPickTransaction)
        XCTAssertFalse(store.canConfirmSelected)
        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertEqual(store.transactionSearchState, .idle)

        await api.releasePreview()
        try await waitUntil("the re-read to finish") { !store.isBusy && store.evidenceSuggestion != nil }
        XCTAssertEqual(store.detail?.summary.receiptId, source.receiptId)
        XCTAssertTrue(store.candidates.isEmpty)
        let calls = await api.calls
        XCTAssertFalse(calls.contains(.detail(source.receiptId, .fx)))
        XCTAssertEqual(Array(calls.suffix(3)), [.search, .evidenceDetail(source.receiptId),
                                                .detail(EvidenceReviewFixture.target.receiptId, .legacy)])
    }

    func testAttachmentConflictWithUnavailableDetailBlocksSave() async throws {
        let api = EvidenceReviewStub(attachError: .staleCandidate, conflictRefreshError: .notFound)
        let store = await openStore(api)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        await store.attachEvidence(suggestion)

        XCTAssertEqual(store.evidenceState, .failed(.staleCandidate))
        XCTAssertNil(store.detail)
        XCTAssertFalse(store.canConfirmSelected)
        await store.confirmSelected()
        let versions = await api.confirmedVersions
        XCTAssertTrue(versions.isEmpty)
    }

    func testWithdrawalClearsSuggestionAndCachedConfirmationCannotWriteAfterRestoration() async throws {
        let api = EvidenceReviewStub()
        let access = EvidenceAccess()
        let store = await openStore(api) { access.isEnabled }
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        access.isEnabled = false
        store.updateMatchAccess()
        await store.attachEvidence(suggestion)
        access.isEnabled = true
        store.updateMatchAccess()
        await store.attachEvidence(suggestion)

        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertEqual(store.evidenceState, .idle)
        let attachments = await api.attachments
        XCTAssertTrue(attachments.isEmpty)
    }

    func testClearingStoreDuringWriteDiscardsResultAndSkipsRefresh() async throws {
        let api = EvidenceReviewStub(holdAttachment: true)
        let store = await openStore(api)
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        let operation = Task { await store.attachEvidence(suggestion) }
        defer { Task { await api.releaseAttachment() } }
        try await waitUntil("the held evidence attachment") { await api.isHoldingAttachment }
        store.clear()
        await api.releaseAttachment()
        await operation.value

        XCTAssertEqual(store.evidenceState, .idle)
        XCTAssertNil(store.detail)
        XCTAssertTrue(store.isCleared)
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == .list }.count, 1)
    }

    func testWithdrawingEvidenceDuringWriteDiscardsEvidenceResultAndStillRefreshesList() async throws {
        let api = EvidenceReviewStub(holdAttachment: true)
        let access = EvidenceAccess()
        let store = await openStore(api) { access.isEnabled }
        let suggestion = try XCTUnwrap(store.evidenceSuggestion)
        let operation = Task { await store.attachEvidence(suggestion) }
        defer { Task { await api.releaseAttachment() } }
        try await waitUntil("the held evidence attachment") { await api.isHoldingAttachment }

        access.isEnabled = false
        store.updateMatchAccess()
        access.isEnabled = true
        store.updateMatchAccess()
        await api.releaseAttachment()
        await operation.value

        XCTAssertEqual(store.evidenceState, .idle)
        XCTAssertNil(store.evidenceSuggestion)
        XCTAssertTrue(store.receipts.isEmpty)
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == .list }.count, 2)
    }

    private static let lateInvoice = ReceiptCandidate(accountId: "sample-account", entryReference: "sample-late-entry",
                                                      matchStrength: .nip, candidateToken: "sample-late-candidate")

    @MainActor
    private final class TestClock {
        private(set) var now = ContinuousClock.now
        func advance(by duration: Duration) { now = now.advanced(by: duration) }
    }

    private func openStore(
        _ api: EvidenceReviewStub, clock: TestClock? = nil, cooldown: ReceiptEvidenceDetailCooldown? = nil,
        scope: ReceiptSessionScope = EvidenceReviewFixture.scope, sessionCommitID: UUID? = nil,
        allowsEvidence: @escaping @MainActor () -> Bool = { true }
    ) async -> ReceiptReviewStore {
        let cooldown = cooldown ?? ReceiptEvidenceDetailCooldown(now: { clock?.now ?? .now })
        await api.setCooldown(cooldown)
        let store = ReceiptReviewStore(api: api, scope: scope, allowsEvidence: allowsEvidence,
                                       evidenceDetailCooldown: cooldown, sessionCommitID: sessionCommitID)
        await store.load()
        await store.select(EvidenceReviewFixture.source.summary)
        return store
    }
}
