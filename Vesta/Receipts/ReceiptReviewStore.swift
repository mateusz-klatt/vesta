import Foundation
import Observation

typealias ReceiptReviewSummary = Components.Schemas.BudgetReceiptSummary

extension ReceiptReviewSummary {
    var shopNameForDisplay: String? { preferredShopName ?? rawShopName }
}

private extension ReceiptReviewSummary {
    var preferredShopName: String? {
        guard let displayShopName, !displayShopName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return displayShopName
    }

    var normalizedRawShopName: String? {
        guard let rawShopName else { return nil }
        let name = ReceiptConfirmLines.normalizeConfirmName(rawShopName).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    var hasBankLink: Bool { linked || linkedTransaction != nil }
    // Draft and needs-review workflows need the web editor and its bank-link controls.
    var isEditableInReview: Bool { status == .imported && !hasBankLink }
    var canConfirmInReview: Bool { isEditableInReview && receiptKind.confirmValue != nil }
}

struct ReceiptMerchantGroup: Equatable, Identifiable {
    let id: String
    var receipts: [ReceiptReviewSummary]

    var name: String? {
        receipts.lazy.compactMap(\.preferredShopName).first ?? receipts.first?.normalizedRawShopName
    }

    var canConfirmWithoutLinking: Bool { id != "unknown" && receipts.contains(where: \.canConfirmInReview) }

    var bulkConfirmationTitle: LocalizedStringResource? {
        guard canConfirmWithoutLinking else { return nil }
        return receipts.allSatisfy(\.canConfirmInReview)
            ? "Confirm all without linking"
            : "Confirm imported without linking"
    }

    static func group(_ receipts: [ReceiptReviewSummary]) -> [ReceiptMerchantGroup] {
        var groups: [String: ReceiptMerchantGroup] = [:]
        var order: [String] = []
        for receipt in receipts {
            let chain = receipt.chainKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id: String
            if let chain, !chain.isEmpty {
                id = "chain:\(chain)"
            } else if let nip = receipt.rawNip, PANRedactor.validNIP(nip) {
                id = "nip:\(nip)"
            } else if let shop = receipt.normalizedRawShopName {
                id = "shop:\(shop.lowercased())"
            } else {
                id = "unknown"
            }
            if groups[id] == nil {
                groups[id] = ReceiptMerchantGroup(id: id, receipts: [])
                order.append(id)
            }
            groups[id]?.receipts.append(receipt)
        }
        return order.compactMap { groups[$0] }
    }
}

struct ReceiptConfirmationOutcome: Equatable, Identifiable {
    enum Status: Equatable { case confirmed, alreadySubmitted, failed }

    let receipt: ReceiptReviewSummary
    let status: Status
    let code: String
    let error: ReceiptError?
    let adjustment: ReceiptTotalAdjustment?
    let linkOutcomeMessage: LocalizedStringResource?
    let fxLink: ReceiptFXWire?

    var id: String { receipt.receiptId }

    static func success(
        _ receipt: ReceiptReviewSummary, alreadySubmitted: Bool = false, adjustment: ReceiptTotalAdjustment? = nil,
        linkOutcomeMessage: LocalizedStringResource? = nil, fxLink: ReceiptFXWire? = nil
    ) -> Self {
        .init(receipt: receipt, status: alreadySubmitted ? .alreadySubmitted : .confirmed,
              code: alreadySubmitted ? "already_submitted" : "confirmed", error: nil, adjustment: adjustment,
              linkOutcomeMessage: linkOutcomeMessage, fxLink: fxLink)
    }

    static func failure(_ receipt: ReceiptReviewSummary, error: ReceiptError) -> Self {
        .init(receipt: receipt, status: .failed, code: error.reviewCode, error: error, adjustment: nil,
              linkOutcomeMessage: nil, fxLink: nil)
    }
}

struct ReceiptEvidenceSuggestion: Equatable, Sendable {
    let sourceReceiptID: String
    let sourceVersion: Int
    let target: ReceiptEvidenceTarget
    var receiptAmount: String?
    var receiptCurrency: String?

    var request: ReceiptEvidenceRequest {
        .init(expectedVersion: sourceVersion, receiptId: sourceReceiptID,
              targetExpectedVersion: target.version, targetReceiptId: target.receiptId)
    }
}

@MainActor
@Observable
final class ReceiptReviewStore {
    enum State: Equatable { case loading, loaded, unauthorized, forbidden, failed }
    enum TransactionSearchState: Equatable {
        case idle, loading, results([BudgetReceiptTransactionSearchItemWire]), failed(ReceiptError)
    }
    enum EvidenceState: Equatable { case idle, attaching, attached, failed(ReceiptError) }

    private let api: any ReceiptReviewAPI
    private let scope: ReceiptSessionScope
    private let allowsMatching: @MainActor () -> Bool
    private let allowsTransactionSearch: @MainActor () -> Bool
    private let allowsTransactionPickerV2: @MainActor () -> Bool
    private let allowsEvidence: @MainActor () -> Bool
    private let allowsGroupDetail: @MainActor () -> Bool
    private let allowsGroupPayment: @MainActor () -> Bool
    private let isCurrent: @MainActor () -> Bool
    private let transactionSearchDebounce: Duration
    private var generation = 0
    private var activeTask: Task<Void, Never>?
    private var listFilter: ReceiptReviewListFilter = .needsAction
    private var receiptContract: ReceiptReviewContract = .fx
    private var staleCandidates: Set<ReceiptForm.CandidateID> = []
    /// Picker rows Hestia refused as taken or stale for the selected receipt; reset with the link choices.
    private var refusedTransactionIDs: Set<String> = []
    private var transactionPickerV2ContractSupported = true
    private var transactionSearchGeneration = 0
    private var transactionSearchTask: Task<Components.Schemas.BudgetReceiptTransactionSearchResult, any Error>?
    private var transactionSearchRequest: Components.Schemas.BudgetReceiptTransactionSearchRequest?
    private var transactionNextCursor: String?
    private var transactionUsedCursors: Set<String> = []
    private var evidenceContractSupported = true
    private var evidenceAccessGeneration = 0
    private var offeredEvidence: ReceiptEvidenceSuggestion?
    private var evidenceResult: EvidenceState = .idle
    /// Hestia's 0.74 detail cooldown for this device session. It outlives the store and is recorded at the API
    /// boundary (see `ReceiptPairing`); the store only reads it.
    private let evidenceDetailCooldown: ReceiptDetailCooldown
    private let groupDetailCooldown: ReceiptDetailCooldown
    /// The login commit this store's device session belongs to; part of the cooldown key.
    private let sessionCommitID: UUID?
    private var receiptGroupGeneration = 0
    private var receiptGroupTask: Task<ReceiptDeviceGroupDetail, any Error>?
    private var groupRetryGeneration = 0
    private var groupRetryTask: Task<Void, Never>?
    private var groupRetryDeadline: ContinuousClock.Instant?
    private var groupPaymentGeneration = 0
    private var selectedReceiptGroup: ReceiptDeviceGroupDetail?
    private var confirmedGroupListGeneration = 0
    private var confirmedGroupListTask: Task<Void, Never>?
    private var confirmedGroupRows: [ReceiptReviewSummary] = []
    private var confirmedGroupNextCursor: ReceiptReviewCursor?
    private var confirmedGroupUsedCursors: Set<String> = []

    private(set) var receipts: [ReceiptReviewSummary] = []
    private(set) var state: State = .loading
    private(set) var failure: ReceiptError?
    private(set) var isBusy = false
    private(set) var isCleared = false
    private(set) var detail: ReceiptDetail?
    private(set) var detailID: String?
    private(set) var candidates: [ReceiptCandidate] = []
    private(set) var selectedCandidate: ReceiptForm.CandidateID?
    private(set) var confirmedReceiptID: String?
    private(set) var outcomes: [ReceiptConfirmationOutcome] = []
    private(set) var transactionSearchState: TransactionSearchState = .idle
    private(set) var transactionConfirmError: ReceiptError?
    private(set) var transactionPaginationError: ReceiptError?
    private(set) var isLoadingMoreTransactions = false
    private(set) var isLoadingReceiptGroup = false
    private(set) var receiptGroupFailure: ReceiptGroupFailure?
    /// Disables "Try again" until hestia's `Retry-After` for group reads has passed. `groupDetailCooldown` holds the
    /// deadline itself, which outlives the sheet and this store.
    private(set) var isGroupRetryDelayed = false
    private let groupRetrySleep: @Sendable (Duration) async throws -> Void
    private(set) var confirmedGroupListState: ConfirmedGroupListState = .idle
    private(set) var isRefreshingConfirmedGroups = false
    private(set) var isShowingConfirmedGroupReceipt = false

    enum ConfirmedGroupListState: Equatable {
        case idle, loaded, unavailable, paginationFailed
        /// hestia refused the list or one of its groups. Asking again would not help.
        case denied(ReceiptGroupFailure)
    }

    var groups: [ReceiptMerchantGroup] { ReceiptMerchantGroup.group(receipts) }
    var isDenied: Bool { state == .unauthorized || state == .forbidden }
    var canMatchReceipts: Bool { !isCleared && isCurrent() && allowsMatching() }
    var candidateRows: [ReceiptCandidateLabels.Row] { ReceiptCandidateLabels.reviewRows(for: candidates) }
    var canEditSelectedReceipt: Bool {
        !isShowingConfirmedGroupReceipt && selectedReceipt?.isEditableInReview == true
            && detail?.summary.isEditableInReview == true
    }
    var hasUnknownSelectedReceiptKind: Bool {
        detail?.summary.receiptKind == .unknown || selectedReceipt?.receiptKind == .unknown
    }
    var canConfirmSelected: Bool {
        !isBusy && canEditSelectedReceipt && (candidates.isEmpty || hasLinkChoice) && confirmLineError == nil
    }
    var canPickTransaction: Bool {
        guard canMatchReceipts, allowsTransactionSearch(), canEditSelectedReceipt, let detail,
              detail.summary.receiptKind == .purchase, confirmLineError == nil else { return false }
        let payment = detail.summary.paymentMethod
        return payment != "cash" && payment != "mixed"
    }
    var hasTransactionPickerV2Access: Bool { canPickTransaction && allowsTransactionPickerV2() }
    var canUseTransactionPickerV2: Bool { transactionPickerV2ContractSupported && hasTransactionPickerV2Access }
    var canLoadMoreTransactions: Bool {
        canPickTransaction && transactionSearchUsesCurrentContract && transactionNextCursor != nil
    }
    var evidenceSuggestion: ReceiptEvidenceSuggestion? {
        canUseEvidence && canEditSelectedReceipt && candidates.isEmpty ? offeredEvidence : nil
    }
    var evidenceState: EvidenceState { canUseEvidence ? evidenceResult : .idle }
    var canAttachEvidence: Bool { !isBusy && evidenceSuggestion != nil }
    var canDiscoverReceiptGroups: Bool { !isCleared && !isDenied && isCurrent() && allowsGroupDetail() }
    var confirmedGroupReceipts: [ReceiptReviewSummary] { canDiscoverReceiptGroups ? confirmedGroupRows : [] }
    var hasMoreConfirmedGroupReceipts: Bool { canDiscoverReceiptGroups && confirmedGroupNextCursor != nil }
    var isLoadingConfirmedGroups: Bool { confirmedGroupListTask != nil }
    var canOpenReceiptGroup: Bool { canDiscoverReceiptGroups && selectedGroupReference != nil }
    /// The group a receipt's badge stands for, or nil when there is no group to open.
    func groupBadge(for receipt: ReceiptReviewSummary) -> ReceiptDeviceGroupReference? {
        guard canDiscoverReceiptGroups, let group = receipt.linkGroup, group.isValid else { return nil }
        return group
    }
    var receiptGroup: ReceiptDeviceGroupDetail? {
        guard canOpenReceiptGroup, var group = selectedReceiptGroup else { return nil }
        if !allowsGroupPayment() { group.linkedTransaction = nil }
        return group
    }
    var totalAdjustment: ReceiptTotalAdjustment? {
        guard case .success(let plan) = selectedLinePlan else { return nil }
        return plan.adjustment
    }
    var confirmLineError: ReceiptError? {
        guard case .failure(let error) = selectedLinePlan else { return nil }
        return error
    }

    private var selectedReceipt: ReceiptReviewSummary? {
        guard let detailID else { return nil }
        return receipts.first { $0.receiptId == detailID }
    }

    private var canUseEvidence: Bool { evidenceContractSupported && canMatchReceipts && allowsEvidence() }
    private var selectedGroupReference: ReceiptDeviceGroupReference? {
        guard let summary = detail?.summary, summary.receiptId == detailID,
              let group = summary.linkGroup, group.isValid else { return nil }
        return group
    }

    private var transactionSearchUsesCurrentContract: Bool {
        guard let transactionSearchRequest else { return false }
        return (transactionSearchRequest.sort != nil) == canUseTransactionPickerV2
    }

    private var selectedLinePlan: Result<ReceiptConfirmLinePlan, ReceiptError>? {
        guard canEditSelectedReceipt, let detail else { return nil }
        guard !hasUnknownSelectedReceiptKind else { return .failure(.rejected("incomplete_receipt")) }
        guard let total = detail.summary.totalAmount.flatMap(ReceiptConfirmLines.normalizeConfirmTotal) else {
            return .failure(.invalidTotal)
        }
        return Self.linePlan(for: detail, total: total).mapError(\.receiptError)
    }

    private(set) var hasLinkChoice = false

    init(api: any ReceiptReviewAPI, scope: ReceiptSessionScope,
         allowsMatching: @escaping @MainActor () -> Bool = { true },
         allowsTransactionSearch: @escaping @MainActor () -> Bool = { false },
         allowsTransactionPickerV2: @escaping @MainActor () -> Bool = { false },
         allowsEvidence: @escaping @MainActor () -> Bool = { false },
         allowsGroupDetail: @escaping @MainActor () -> Bool = { false },
         allowsGroupPayment: @escaping @MainActor () -> Bool = { false },
         isCurrent: @escaping @MainActor () -> Bool = { true },
         transactionSearchDebounce: Duration = .milliseconds(350),
         evidenceDetailCooldown: ReceiptDetailCooldown? = nil, groupDetailCooldown: ReceiptDetailCooldown? = nil,
         sessionCommitID: UUID? = nil,
         groupRetrySleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.api = api
        self.scope = scope
        self.allowsMatching = allowsMatching
        self.allowsTransactionSearch = allowsTransactionSearch
        self.allowsTransactionPickerV2 = allowsTransactionPickerV2
        self.allowsEvidence = allowsEvidence
        self.allowsGroupDetail = allowsGroupDetail
        self.allowsGroupPayment = allowsGroupPayment
        self.isCurrent = isCurrent
        self.transactionSearchDebounce = transactionSearchDebounce
        self.evidenceDetailCooldown = evidenceDetailCooldown ?? ReceiptDetailCooldown()
        self.groupDetailCooldown = groupDetailCooldown ?? ReceiptDetailCooldown()
        self.sessionCommitID = sessionCommitID
        self.groupRetrySleep = groupRetrySleep
    }

    func load() async {
        guard let request = reserve() else { return }
        isShowingConfirmedGroupReceipt = false
        receipts = []
        detail = nil
        detailID = nil
        clearLinkChoices()
        clearEvidence()
        confirmedReceiptID = nil
        outcomes = []
        failure = nil
        state = .loading
        await run(request) { await self.performLoad(request) }
    }

    func select(_ receipt: ReceiptReviewSummary) async {
        guard let request = reserve() else { return }
        isShowingConfirmedGroupReceipt = false
        detail = nil
        detailID = receipt.receiptId
        clearLinkChoices()
        clearEvidence()
        confirmedReceiptID = nil
        failure = nil
        let evidenceAccess = evidenceAccessGeneration
        await run(request) {
            await self.performSelect(receipt, request: request, evidenceAccess: evidenceAccess)
        }
    }

    private func performSelect(
        _ receipt: ReceiptReviewSummary, request: Int, evidenceAccess: Int, requiresEvidence: Bool = false
    ) async {
        do {
            let (result, evidenceTarget) = try await loadSelectedReceiptDetail(
                id: receipt.receiptId, previewsEvidence: receipt.isEditableInReview,
                requiresEvidence: requiresEvidence, request: request, evidenceAccess: evidenceAccess
            )
            guard isCurrent(request) else { return }
            let summary = result.receipt.summary
            guard try canReview(summary, for: receipt, selectingDetail: true) else { return }
            applySelectedDetail(result, listed: receipt)
            if canEditSelectedReceipt, let evidenceTarget, result.candidates?.isEmpty != false {
                await loadEvidenceSuggestion(
                    evidenceTarget, source: summary, request: request, evidenceAccess: evidenceAccess
                )
            }
        } catch {
            publish(error, request: request)
        }
    }

    /// A transaction-search 404 means hestia no longer has the selected receipt as it was loaded. The cached detail is
    /// dropped at once so its candidates and picker stop being actionable, then re-read the way `select` reads it: at
    /// 0.74 while evidence is usable, and never below 0.74 while an evidence target was on offer. The re-read runs on
    /// its own task, so closing the picker that saw the 404 cannot cancel it. Rows hestia refused for this receipt stay
    /// excluded across the re-read; they reset when the receipt changes, the list reloads or the session is wiped.
    private func reloadSelectedDetailAfterNotFound(request review: Int) {
        guard isCurrent(review), let receipt = selectedReceipt, detail != nil else { return }
        let requiresEvidence = evidenceSuggestion != nil
        let refused = refusedTransactionIDs
        detail = nil
        clearLinkChoices()
        refusedTransactionIDs = refused
        clearEvidence()
        guard let request = reserve() else {
            publish(ReceiptError.notFound, request: review)
            return
        }
        // Captured before the first await of the re-read and rechecked by it after every suspension.
        let evidenceAccess = evidenceAccessGeneration
        Task { @MainActor in
            await self.run(request) {
                await self.performSelect(receipt, request: request, evidenceAccess: evidenceAccess,
                                         requiresEvidence: requiresEvidence)
            }
        }
    }

    func loadConfirmedGroupReceipts() async {
        guard !Task.isCancelled, canDiscoverReceiptGroups, !isRefreshingConfirmedGroups else { return }
        closeConfirmedGroupSelection()
        await loadConfirmedGroupPage(cursor: nil)
    }

    func loadMoreConfirmedGroupReceipts() async {
        guard !Task.isCancelled, canDiscoverReceiptGroups, confirmedGroupListTask == nil,
              let cursor = confirmedGroupNextCursor else { return }
        await loadConfirmedGroupPage(cursor: cursor)
    }

    private func loadConfirmedGroupPage(cursor: ReceiptReviewCursor?) async {
        confirmedGroupListGeneration += 1
        let request = confirmedGroupListGeneration
        confirmedGroupListTask?.cancel()
        isRefreshingConfirmedGroups = cursor == nil
        let task = Task { @MainActor in await self.performConfirmedGroupLoad(request, cursor: cursor) }
        confirmedGroupListTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if request == confirmedGroupListGeneration {
            confirmedGroupListTask = nil
            isRefreshingConfirmedGroups = false
        }
    }

    @discardableResult
    func selectConfirmedGroupReceipt(id: String) -> Bool {
        guard !isBusy, !isRefreshingConfirmedGroups,
              let receipt = confirmedGroupReceipts.first(where: { $0.receiptId == id }) else { return false }
        closeReceiptGroup()
        cancelTransactionSearch()
        clearLinkChoices()
        clearEvidence()
        isShowingConfirmedGroupReceipt = true
        detailID = id
        detail = .init(summary: receipt, lines: [])
        return true
    }

    func closeConfirmedGroupSelection(receiptID: String? = nil) {
        guard isShowingConfirmedGroupReceipt, receiptID == nil || detailID == receiptID else { return }
        closeReceiptGroup()
        isShowingConfirmedGroupReceipt = false
        detailID = nil
        detail = nil
    }

    func closeConfirmedGroupDiscovery() {
        confirmedGroupListGeneration += 1
        confirmedGroupListTask?.cancel()
        confirmedGroupListTask = nil
        isRefreshingConfirmedGroups = false
        confirmedGroupRows = []
        confirmedGroupNextCursor = nil
        confirmedGroupUsedCursors = []
        confirmedGroupListState = .idle
        closeConfirmedGroupSelection()
    }

    private func denyConfirmedGroupDiscovery(_ state: ConfirmedGroupListState) {
        closeConfirmedGroupDiscovery()
        confirmedGroupListState = state
    }

    func canSelectCandidate(_ candidate: ReceiptCandidate) -> Bool {
        guard !isBusy, canEditSelectedReceipt, canMatchReceipts, candidates.contains(candidate),
              !staleCandidates.contains(ReceiptForm.CandidateID(candidate)) else { return false }
        guard let fx = candidate.fx else { return true }
        return receiptContract == .fx && !fx.conflicting
    }

    func selectCandidate(_ candidate: ReceiptCandidate?) {
        guard !isBusy, !isCleared, canEditSelectedReceipt else { return }
        if let candidate {
            guard canSelectCandidate(candidate) else { return }
            selectedCandidate = ReceiptForm.CandidateID(candidate)
        } else {
            selectedCandidate = nil
        }
        hasLinkChoice = true
    }

    func updateMatchAccess() {
        if !canDiscoverReceiptGroups { closeConfirmedGroupDiscovery() }
        if !canPickTransaction || (transactionSearchRequest != nil && !transactionSearchUsesCurrentContract) {
            cancelTransactionSearch()
        }
        if !canUseEvidence { clearEvidence() }
        if !canOpenReceiptGroup { closeReceiptGroup() }
        if !allowsGroupPayment() {
            groupPaymentGeneration += 1
            selectedReceiptGroup?.linkedTransaction = nil
        }
        guard !canMatchReceipts else { return }
        clearLinkChoices()
    }

    func loadReceiptGroup() async {
        guard !Task.isCancelled, !isBusy, canOpenReceiptGroup, !isLoadingReceiptGroup,
              let reference = selectedGroupReference, let receiptID = detailID else { return }
        if let active = groupDetailCooldown.active(for: scope, sessionCommitID: sessionCommitID) {
            selectedReceiptGroup = nil
            receiptGroupFailure = .rateLimited
            delayGroupRetry(remaining: active.remaining, deadline: active.deadline)
            return
        }
        let review = generation
        let cooldownAtStart = groupDetailCooldown.recordGeneration(for: scope, sessionCommitID: sessionCommitID)
        receiptGroupGeneration += 1
        let group = receiptGroupGeneration
        let payment = groupPaymentGeneration
        let mayReadPayment = allowsGroupPayment()
        isLoadingReceiptGroup = true
        selectedReceiptGroup = nil
        receiptGroupFailure = nil
        defer {
            if group == receiptGroupGeneration {
                receiptGroupTask = nil
                isLoadingReceiptGroup = false
            }
        }
        let task = Task { [api, scope] in
            try Task.checkCancellation()
            return try await api.receiptGroupDetail(id: reference.id, scope: scope)
        }
        receiptGroupTask = task
        do {
            let detail = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard isCurrentReceiptGroup(review, group) else { return }
            guard var result = detail.validated(for: reference, selectedReceiptID: receiptID) else {
                receiptGroupFailure = detail.members.isEmpty ? .empty : .changed
                return
            }
            if !mayReadPayment || payment != groupPaymentGeneration || !allowsGroupPayment() {
                result.linkedTransaction = nil
            }
            selectedReceiptGroup = result
        } catch {
            guard isCurrentReceiptGroup(review, group), !APIError.isCancellation(error) else { return }
            let failure = ReceiptError.wrap(error)
            // The API boundary has already recorded the deadline, also for a sheet closed meanwhile.
            if case .rateLimited(let retryAfter) = failure {
                if let active = groupDetailCooldown.active(for: scope, sessionCommitID: sessionCommitID) {
                    delayGroupRetry(remaining: active.remaining, deadline: active.deadline)
                } else if groupDetailCooldown.recordGeneration(for: scope, sessionCommitID: sessionCommitID) == cooldownAtStart {
                    let delay = min(max(0, retryAfter ?? ReceiptRateLimit.defaultRetryAfter),
                                    ReceiptRateLimit.maximumRetryAfter)
                    delayGroupRetry(remaining: delay,
                                    deadline: groupDetailCooldown.currentInstant().advanced(by: .seconds(delay)))
                }
            }
            if failure == .forbidden, isShowingConfirmedGroupReceipt {
                denyConfirmedGroupDiscovery(.denied(.noAccess))
            } else if failure.isAccessDenial, failure != .forbidden {
                publish(failure, request: review)
            } else {
                receiptGroupFailure = ReceiptGroupFailure(failure)
            }
        }
    }

    private func delayGroupRetry(remaining: TimeInterval, deadline: ContinuousClock.Instant) {
        let delay = min(max(0, remaining), ReceiptRateLimit.maximumRetryAfter)
        guard delay > 0 else { return }
        if isGroupRetryDelayed, let groupRetryDeadline, deadline <= groupRetryDeadline { return }
        groupRetryTask?.cancel()
        groupRetryGeneration += 1
        let token = groupRetryGeneration
        groupRetryDeadline = deadline
        isGroupRetryDelayed = true
        groupRetryTask = Task { [weak self, groupRetrySleep] in
            try? await groupRetrySleep(.seconds(delay))
            guard let self, !Task.isCancelled, !self.isCleared, self.groupRetryGeneration == token else { return }
            self.groupRetryTask = nil
            self.groupRetryDeadline = nil
            self.isGroupRetryDelayed = false
            if self.isCurrent(),
               let latest = self.groupDetailCooldown.active(for: self.scope, sessionCommitID: self.sessionCommitID),
               latest.deadline > deadline {
                self.delayGroupRetry(remaining: latest.remaining, deadline: latest.deadline)
            }
        }
    }

    private func cancelGroupRetry() {
        groupRetryGeneration += 1
        groupRetryTask?.cancel()
        groupRetryTask = nil
        groupRetryDeadline = nil
        isGroupRetryDelayed = false
    }

    func closeReceiptGroup() {
        receiptGroupGeneration += 1
        receiptGroupTask?.cancel()
        receiptGroupTask = nil
        selectedReceiptGroup = nil
        receiptGroupFailure = nil
        isLoadingReceiptGroup = false
    }

    private func isCurrentReceiptGroup(_ review: Int, _ group: Int) -> Bool {
        group == receiptGroupGeneration && isCurrent(review) && canOpenReceiptGroup
    }

    func searchTransactions(_ rawQuery: String, sort: ReceiptTransactionSort = .date, includeLinked: Bool = false) async {
        guard !Task.isCancelled, !isBusy else { return }
        cancelTransactionSearch()
        guard canPickTransaction, let detailID else { return }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        var request = Components.Schemas.BudgetReceiptTransactionSearchRequest(receiptId: detailID, wide: true)
        if query.utf8.count <= 80, query.wholeMatch(of: /[0-9]+(?:[.,][0-9]+)?/) != nil {
            let amount = query.replacingOccurrences(of: ",", with: ".")
            request.amountMin = amount
            request.amountMax = amount
        } else {
            // A custom amount bound replaces the receipt-relative range so text can find other totals.
            request.amountMin = "0"
            request.query = String(query.unicodeScalars.prefix(128))
        }
        if canUseTransactionPickerV2 {
            request.sort = sort
            request.includeLinked = includeLinked
        }
        transactionSearchRequest = request
        transactionSearchState = .loading
        await runTransactionSearch(request, appendingTo: nil, reviewGeneration: generation,
                                   searchGeneration: transactionSearchGeneration)
    }

    func loadMoreTransactions() async {
        guard !Task.isCancelled, !isBusy, !isLoadingMoreTransactions, canLoadMoreTransactions,
              let cursor = transactionNextCursor, var request = transactionSearchRequest,
              case .results(let items) = transactionSearchState else { return }
        request.cursor = cursor
        isLoadingMoreTransactions = true
        transactionPaginationError = nil
        await runTransactionSearch(request, appendingTo: items, reviewGeneration: generation,
                                   searchGeneration: transactionSearchGeneration)
    }

    func cancelTransactionSearch() {
        transactionSearchGeneration += 1
        transactionSearchTask?.cancel()
        transactionSearchTask = nil
        transactionSearchRequest = nil
        transactionNextCursor = nil
        transactionUsedCursors = []
        transactionSearchState = .idle
        transactionConfirmError = nil
        transactionPaginationError = nil
        isLoadingMoreTransactions = false
    }

    func transactionCurrencyMatches(_ transaction: BudgetReceiptTransactionSearchItemWire) -> Bool {
        transaction.currency == detail?.summary.currency
    }

    func canConfirmTransaction(_ transaction: BudgetReceiptTransactionSearchItemWire) -> Bool {
        guard !isBusy, !isLoadingMoreTransactions, canPickTransaction, transactionSearchUsesCurrentContract,
              transaction.linkedTo == nil, !refusedTransactionIDs.contains(transaction.id),
              transactionCurrencyMatches(transaction), case .results(let items) = transactionSearchState else {
            return false
        }
        return items.contains(transaction)
    }

    func confirmTransaction(_ transaction: BudgetReceiptTransactionSearchItemWire) async {
        guard !Task.isCancelled, canConfirmTransaction(transaction), let detail, let summary = selectedReceipt else { return }
        // Captured before the first await: a refusal may only prune the result set it was picked from.
        let search = transactionSearchGeneration
        do {
            let confirmation = try Self.confirmation(for: detail, link: .transaction(.init(transactionId: transaction.id)))
            guard let request = reserve(keepingTransactionResults: true) else { return }
            transactionConfirmError = nil
            await run(request) {
                guard self.canPickTransaction else { return }
                await self.performConfirm(confirmation, summary: summary, request: request, clearDetail: true,
                                          transaction: transaction, transactionSearch: search)
            }
        } catch {
            transactionConfirmError = error
        }
    }

    func attachEvidence(_ suggestion: ReceiptEvidenceSuggestion) async {
        guard !Task.isCancelled, canAttachEvidence, suggestion == evidenceSuggestion, let operation = reserve() else { return }
        // Captured before the first await: the conflict refresh below may only re-read under this evidence access.
        let evidenceAccess = evidenceAccessGeneration
        evidenceResult = .attaching
        defer {
            if generation == operation, evidenceResult == .attaching { evidenceResult = .idle }
        }
        await run(operation) {
            guard self.evidenceSuggestion == suggestion else { return }
            await self.performAttachEvidence(suggestion, request: operation, evidenceAccess: evidenceAccess)
        }
    }

    func confirmSelected() async {
        guard canConfirmSelected, let detail, let summary = selectedReceipt,
              summary.canConfirmInReview else { return }
        let candidate: ReceiptCandidate?
        if let selectedCandidate {
            guard let chosen = candidates.first(where: { ReceiptForm.CandidateID($0) == selectedCandidate }),
                  canSelectCandidate(chosen) else { return }
            candidate = chosen
        } else {
            candidate = nil
        }
        do {
            let link = candidate.map {
                ReceiptConfirmRequest.Link.candidate(.init(accountId: $0.accountId, candidateToken: $0.candidateToken,
                                                           entryReference: $0.entryReference))
            }
            let confirmation = try Self.confirmation(for: detail, link: link)
            guard let operation = reserve() else { return }
            await run(operation) {
                await self.performConfirm(confirmation, summary: summary, request: operation, clearDetail: true,
                                          candidate: candidate)
            }
        } catch {
            failure = error
        }
    }

    func confirmMerchant(_ group: ReceiptMerchantGroup) async {
        guard group.canConfirmWithoutLinking, let operation = reserve() else { return }
        let currentReceipts = Set(receipts)
        outcomes = []
        failure = nil
        await run(operation) {
            for summary in group.receipts where summary.canConfirmInReview && currentReceipts.contains(summary) {
                guard self.isCurrent(operation) else { return }
                do {
                    let result = try await self.loadReceiptDetail(id: summary.receiptId, request: operation)
                    guard self.isCurrent(operation) else { return }
                    guard try self.canReview(result.receipt.summary, for: summary, selectingDetail: false) else { continue }
                    guard result.receipt.summary.version == summary.version else { throw ReceiptError.versionConflict }
                    let confirmation: Confirmation
                    do throws(ReceiptError) {
                        confirmation = try Self.confirmation(for: result.receipt, link: nil)
                    } catch {
                        self.record(.failure(summary, error: error))
                        continue
                    }
                    await self.performConfirm(confirmation, summary: summary, request: operation, clearDetail: false)
                    if self.isCleared { return }
                } catch {
                    if self.recordFailure(error, summary: summary, request: operation) { return }
                }
            }
        }
    }

    func clear() {
        generation += 1
        activeTask?.cancel()
        activeTask = nil
        wipe()
        failure = nil
        outcomes = []
        isBusy = false
        isCleared = true
        state = .loading
    }

    nonisolated static func preselectedCandidate(from candidates: [ReceiptCandidate]) -> ReceiptCandidate? {
        guard candidates.count == 1, let candidate = candidates.first,
              candidate.creditDebitIndicator != .unknown, candidate.fx?.conflicting != true,
              candidate.fx?.source != .unknown else { return nil }
        switch candidate.matchStrength {
        case .id, .nip, .distinctive: return candidate
        case .strong: return candidate.fx == nil ? nil : candidate
        case .generic, .none, .medium, .weak, .ambiguous, .unknown: return nil
        }
    }

    private func canReview(
        _ current: ReceiptReviewSummary, for summary: ReceiptReviewSummary, selectingDetail: Bool
    ) throws -> Bool {
        guard current.receiptId == summary.receiptId else { throw ReceiptError.versionConflict }
        if selectingDetail && (summary.status != .imported || current.status == .unknown) { return true }
        guard summary.status == .imported else { throw ReceiptError.versionConflict }
        if current.status == .confirmed {
            finishConfirmation(summary, alreadySubmitted: true, clearDetail: selectingDetail)
            return false
        }
        guard current.status == .imported, current.hasBankLink == summary.hasBankLink,
              selectingDetail || !current.hasBankLink else { throw ReceiptError.versionConflict }
        return true
    }

    private struct Confirmation {
        let request: ReceiptConfirmRequest
        let adjustment: ReceiptTotalAdjustment?
    }

    private static func linePlan(
        for detail: ReceiptDetail, total: String
    ) -> Result<ReceiptConfirmLinePlan, ReceiptConfirmLineError> {
        Result { () throws(ReceiptConfirmLineError) in
            try ReceiptConfirmLines.planConfirmLines(
                documentKind: detail.summary.documentKind, originalLines: detail.lines,
                draftLines: detail.lines, total: total
            )
        }
    }

    private static func confirmation(
        for detail: ReceiptDetail, link: ReceiptConfirmRequest.Link?
    ) throws(ReceiptError) -> Confirmation {
        let summary = detail.summary
        let time = summary.receiptTime == "" ? nil : summary.receiptTime
        let incomplete = ReceiptError.rejected("incomplete_receipt")
        guard let receiptKind = summary.receiptKind.confirmValue,
              let day = summary.receiptDate.flatMap(ReceiptDay.init(iso:)),
              let currency = summary.currency, currency.wholeMatch(of: /[A-Z]{3}/) != nil,
              time.map(ReceiptForm.validTime) != false else { throw incomplete }
        guard let total = summary.totalAmount.flatMap(ReceiptConfirmLines.normalizeConfirmTotal) else { throw .invalidTotal }
        let payment = summary.paymentMethod.flatMap(ReceiptConfirmRequest.PaymentMethodPayload.init(rawValue:)) ?? .unknown
        guard link == nil || (payment != .cash && payment != .mixed) else { throw incomplete }

        let plan: ReceiptConfirmLinePlan
        switch linePlan(for: detail, total: total) {
        case .success(let result): plan = result
        case .failure(let error): throw error.receiptError
        }
        let lines = ReceiptConfirmLines.linesForRequest(
            plan, documentKind: summary.documentKind, originalLines: detail.lines, draftLines: detail.lines,
            invoiceNumber: summary.invoiceNumber, draftShopName: summary.rawShopName ?? "",
            storedShopName: summary.rawShopName, total: total
        )
        let request = ReceiptConfirmRequest(
            currency: currency, expectedVersion: summary.version, lines: lines, link: link,
            paymentMethod: payment, receiptDate: day.iso, receiptId: summary.receiptId,
            receiptKind: receiptKind,
            receiptTime: time, totalAmount: total
        )
        return Confirmation(request: request, adjustment: plan.adjustment)
    }

    private func reserve(keepingTransactionResults: Bool = false) -> Int? {
        guard !isBusy, !isCleared, !isDenied, isCurrent() else { return nil }
        closeReceiptGroup()
        if !keepingTransactionResults { cancelTransactionSearch() }
        activeTask?.cancel()
        generation += 1
        isBusy = true
        return generation
    }

    private func run(_ request: Int, _ work: @escaping @MainActor () async -> Void) async {
        defer {
            if generation == request {
                activeTask = nil
                isBusy = false
            }
        }
        guard isCurrent(request) else { return }
        let task = Task { @MainActor in
            guard isCurrent(request) else { return }
            await work()
        }
        activeTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runTransactionSearch(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest,
        appendingTo items: [BudgetReceiptTransactionSearchItemWire]?, reviewGeneration: Int, searchGeneration: Int
    ) async {
        defer {
            if searchGeneration == transactionSearchGeneration {
                if !isCurrentSearch(reviewGeneration, searchGeneration) {
                    cancelTransactionSearch()
                } else {
                    transactionSearchTask = nil
                    isLoadingMoreTransactions = false
                    if transactionSearchState == .loading { transactionSearchState = .idle }
                }
            }
        }
        guard isCurrentSearch(reviewGeneration, searchGeneration) else { return }
        var request = request
        var items = items
        do {
            let page: Components.Schemas.BudgetReceiptTransactionSearchResult
            do {
                page = try await fetchTransactionPage(request, debounced: items == nil,
                                                      reviewGeneration: reviewGeneration, searchGeneration: searchGeneration)
            } catch ReceiptError.unsupportedContractVersion where request.sort != nil {
                guard isCurrentSearch(reviewGeneration, searchGeneration) else { return }
                transactionPickerV2ContractSupported = false
                // Start over rather than carrying v2 results or cursors into the legacy search.
                request.sort = nil
                request.includeLinked = nil
                request.cursor = nil
                items = nil
                transactionSearchRequest = request
                transactionNextCursor = nil
                transactionUsedCursors = []
                transactionConfirmError = nil
                isLoadingMoreTransactions = false
                transactionSearchState = .loading
                page = try await fetchTransactionPage(request, debounced: false,
                                                      reviewGeneration: reviewGeneration, searchGeneration: searchGeneration)
            }
            guard isCurrentSearch(reviewGeneration, searchGeneration) else { return }
            if let cursor = request.cursor { transactionUsedCursors.insert(cursor) }
            transactionNextCursor = page.nextCursor.flatMap { cursor in
                cursor.isEmpty || transactionUsedCursors.contains(cursor) ? nil : cursor
            }
            let previous = items ?? []
            var seen = Set(previous.map(\.id)).union(refusedTransactionIDs)
            let visible = page.items.filter { item in
                (request.includeLinked == true || item.linkedTo == nil) && seen.insert(item.id).inserted
            }
            transactionSearchState = .results(previous + visible)
        } catch {
            guard isCurrentSearch(reviewGeneration, searchGeneration), !APIError.isCancellation(error) else { return }
            let wrapped = ReceiptError.wrap(error)
            if wrapped.isAccessDenial && wrapped != .forbidden { publish(wrapped, request: reviewGeneration) }
            else if wrapped == .notFound { reloadSelectedDetailAfterNotFound(request: reviewGeneration) }
            else if items == nil { transactionSearchState = .failed(wrapped) }
            else { transactionPaginationError = wrapped }
        }
    }

    private func fetchTransactionPage(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest,
        debounced: Bool, reviewGeneration: Int, searchGeneration: Int
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult {
        let task = Task { @MainActor in
            if debounced { try await Task.sleep(for: transactionSearchDebounce) }
            guard isCurrentSearch(reviewGeneration, searchGeneration) else { throw CancellationError() }
            return try await api.searchReceiptTransactions(request, scope: scope)
        }
        transactionSearchTask = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func isCurrentSearch(_ reviewGeneration: Int, _ searchGeneration: Int) -> Bool {
        searchGeneration == transactionSearchGeneration && isCurrent(reviewGeneration) && canPickTransaction
            && transactionSearchUsesCurrentContract
    }

    private func performLoad(_ request: Int) async {
        var loaded: [ReceiptReviewSummary] = []
        var ids: Set<String> = []
        var cursor: ReceiptReviewCursor?
        var cursors: Set<String> = []
        do {
            while true {
                let page: ReceiptReviewPage
                do {
                    page = try await api.listReviewReceipts(cursor: cursor, firstPageFilter: listFilter, scope: scope)
                } catch ReceiptError.unsupportedContractVersion where cursor == nil && listFilter == .needsAction {
                    guard isCurrent(request) else { return }
                    listFilter = .imported
                    continue
                }
                guard isCurrent(request) else { return }
                loaded.append(contentsOf: page.receipts.filter {
                    $0.status != .confirmed && ids.insert($0.receiptId).inserted
                })
                guard let next = page.nextCursor, !next.value.isEmpty, cursors.insert(next.value).inserted else { break }
                cursor = next
            }
            receipts = loaded
            state = .loaded
            failure = nil
        } catch {
            publish(error, request: request)
        }
    }

    private func performConfirmedGroupLoad(_ request: Int, cursor: ReceiptReviewCursor?) async {
        guard isCurrentConfirmedGroupList(request) else { return }
        do {
            let page = try await api.listReviewReceipts(cursor: cursor, firstPageFilter: .confirmedGroups, scope: scope)
            guard isCurrentConfirmedGroupList(request) else { return }
            if cursor == nil {
                confirmedGroupRows = []
                confirmedGroupUsedCursors = []
            }
            var ids = Set(confirmedGroupRows.map(\.receiptId))
            for var receipt in page.receipts where receipt.status == .confirmed && receipt.linked
                && receipt.linkGroup?.isValid == true && ids.insert(receipt.receiptId).inserted {
                receipt.linkedAccountId = nil
                receipt.linkedEntryRef = nil
                receipt.linkedTransaction = nil
                confirmedGroupRows.append(receipt)
            }
            if let cursor { confirmedGroupUsedCursors.insert(cursor.value) }
            confirmedGroupNextCursor = page.nextCursor.flatMap { next in
                next.filter == .confirmedGroups && !next.value.isEmpty && !confirmedGroupUsedCursors.contains(next.value)
                    ? next : nil
            }
            confirmedGroupListState = .loaded
        } catch {
            guard isCurrentConfirmedGroupList(request), !APIError.isCancellation(error) else { return }
            let failure = ReceiptError.wrap(error)
            if failure == .forbidden || failure == .disabled {
                denyConfirmedGroupDiscovery(.denied(ReceiptGroupFailure(failure)))
            } else if failure.isAccessDenial {
                denyConfirmedGroupDiscovery(.unavailable)
            } else {
                confirmedGroupListState = cursor == nil ? .unavailable : .paginationFailed
            }
        }
    }

    private func isCurrentConfirmedGroupList(_ request: Int) -> Bool {
        request == confirmedGroupListGeneration && !Task.isCancelled && canDiscoverReceiptGroups
    }

    private func loadReceiptDetail(
        id: String, request: Int, stillWanted: @MainActor () -> Bool = { true }
    ) async throws -> ReceiptDetailResult {
        try await withReceiptContract(request: request, stillWanted: stillWanted) { contract in
            try await api.receiptDetail(id: id, scope: scope, contract: contract)
        }
    }

    private func applySelectedDetail(_ result: ReceiptDetailResult, listed receipt: ReceiptReviewSummary?) {
        var detail = result.receipt
        if let receipt, detail.summary.version == receipt.version {
            detail.summary.displayShopName = detail.summary.preferredShopName ?? receipt.preferredShopName
            if detail.summary.hasBankLink {
                detail.summary.linkedTransaction = detail.summary.linkedTransaction ?? receipt.linkedTransaction
            }
        }
        self.detail = detail
        guard canEditSelectedReceipt else { return }
        let payment = detail.summary.paymentMethod
        if canMatchReceipts && payment != "cash" && payment != "mixed" {
            // The FX header also exposes match rules this review screen does not present.
            candidates = (result.candidates ?? []).filter {
                $0.fx != nil ? receiptContract == .fx : $0.matchRule == nil
            }
        }
        if receipt?.hasUnknownReviewMetadata == false && !detail.hasUnknownReviewMetadata &&
            !hasUnknownSelectedReceiptKind {
            selectedCandidate = Self.preselectedCandidate(from: candidates).map(ReceiptForm.CandidateID.init)
            hasLinkChoice = selectedCandidate != nil
        }
    }

    /// Reads the selected receipt at 0.74 while evidence is usable, so hestia's suppression of weak or late-invoice
    /// candidates in favour of `evidence_target` holds. Only an unsupported contract or a 403 for the evidence-aware
    /// read (hestia 0.74 requires `budget.receipts.match` there, while the ordinary detail accepts the view grant alone)
    /// falls back to the ordinary detail, and only while the evidence access captured before the read is still current.
    /// An answer from an older evidence access is dropped, unless evidence has since become unusable for a plain
    /// select; with `requiresEvidence` (a target is already known) it is always dropped. Any other failure is surfaced
    /// as is, including a 429, whose `Retry-After` the API boundary has already recorded in the session's cooldown:
    /// until it passes no 0.74 detail is requested, the rate-limit failure is surfaced again instead, and the first
    /// retry after it stays at 0.74. The ordinary read is rechecked after its await like the 0.74 one.
    private func loadSelectedReceiptDetail(
        id: String, previewsEvidence: Bool, requiresEvidence: Bool = false, request: Int, evidenceAccess: Int
    ) async throws -> (ReceiptDetailResult, ReceiptEvidenceTarget?) {
        var fallsBack = false
        if isCurrentEvidence(request, evidenceAccess), previewsEvidence {
            if let remaining = evidenceDetailCooldown.remaining(for: scope, sessionCommitID: sessionCommitID) {
                throw ReceiptError.rateLimited(retryAfter: remaining)
            }
            do {
                let preview = try await api.receiptDetailForEvidence(id: id, scope: scope)
                if isCurrentEvidence(request, evidenceAccess), detailID == id { return (preview, preview.evidenceTarget) }
            } catch ReceiptError.unsupportedContractVersion where isCurrentEvidence(request, evidenceAccess) {
                evidenceContractSupported = false
                fallsBack = true
            } catch ReceiptError.forbidden where isCurrentEvidence(request, evidenceAccess) {
                // Plain review remains available when only evidence access is denied.
                fallsBack = true
            } catch let error where Self.isEvidenceFallback(error) && !isCurrentEvidence(request, evidenceAccess) {
                // Evidence access moved while the 0.74 read was in flight: decided below, never from this answer.
            }
        }
        // Without a current 403 or unsupported answer, the ordinary detail is only for a receipt that previews no
        // evidence, or for evidence that is no longer usable while no target is known. A 0.74 read that was skipped
        // or answered under a stale evidence access (even one that went stale before the request) is dropped when
        // evidence is usable now, since a newer access may suppress candidates again.
        if previewsEvidence, !fallsBack, requiresEvidence || canUseEvidence { throw CancellationError() }
        guard isCurrent(request) else { throw CancellationError() }
        // Captured before the ordinary read's first await and rechecked after every suspension in it: evidence that
        // became usable (or a new evidence access) meanwhile may suppress these candidates, and the selection may have
        // moved on.
        let ordinaryAccess = evidenceAccessGeneration
        let ordinaryUsesEvidence = canUseEvidence
        let ordinaryStillApplies: @MainActor () -> Bool = {
            self.detailID == id && ordinaryAccess == self.evidenceAccessGeneration
                && ordinaryUsesEvidence == self.canUseEvidence
        }
        let result = try await loadReceiptDetail(id: id, request: request, stillWanted: ordinaryStillApplies)
        guard isCurrent(request), ordinaryStillApplies() else { throw CancellationError() }
        return (result, nil)
    }

    private func loadEvidenceSuggestion(
        _ target: ReceiptEvidenceTarget, source: ReceiptReviewSummary, request: Int, evidenceAccess: Int
    ) async {
        guard isCurrentEvidence(request, evidenceAccess), target.receiptId != source.receiptId else { return }
        var suggestion = ReceiptEvidenceSuggestion(
            sourceReceiptID: source.receiptId, sourceVersion: source.version, target: target
        )
        do {
            // The evidence target only contains receipt identity, merchant and date.
            let summary = try await api.receiptDetail(id: target.receiptId, scope: scope, contract: .legacy).receipt.summary
            guard isCurrentEvidence(request, evidenceAccess) else { return }
            guard summary.receiptId == target.receiptId, summary.version == target.version,
                  summary.status == .confirmed, summary.hasBankLink else {
                evidenceResult = .failed(.staleCandidate)
                return
            }
            suggestion.receiptAmount = summary.totalAmount
            suggestion.receiptCurrency = summary.currency
        } catch {
            guard isCurrentEvidence(request, evidenceAccess), !APIError.isCancellation(error) else { return }
            // A missing target or a rate-limited lookup fails the suggestion rather than offering it without an amount.
            let failure = ReceiptError.wrap(error)
            if case .rateLimited = failure {
                evidenceResult = .failed(failure)
                return
            }
            if failure == .notFound {
                evidenceResult = .failed(.notFound)
                return
            }
        }
        offeredEvidence = suggestion
    }

    private func withReceiptContract<Value>(
        request: Int, requiresFX: Bool = false, stillWanted: @MainActor () -> Bool = { true },
        _ operation: @MainActor (ReceiptReviewContract) async throws -> Value
    ) async throws -> Value {
        if requiresFX && receiptContract == .legacy { throw ReceiptError.staleCandidate }
        do {
            return try await operation(receiptContract)
        } catch ReceiptError.unsupportedContractVersion where receiptContract == .fx {
            guard isCurrent(request) else { throw CancellationError() }
            receiptContract = .legacy
            // A legacy confirm cannot consume a token issued for an FX candidate.
            if requiresFX { throw ReceiptError.staleCandidate }
            // Don't spend another request on a result the caller would drop.
            guard stillWanted() else { throw CancellationError() }
            return try await operation(.legacy)
        }
    }

    private func performConfirm(
        _ confirmation: Confirmation, summary: ReceiptReviewSummary, request: Int, clearDetail: Bool,
        candidate: ReceiptCandidate? = nil,
        transaction: BudgetReceiptTransactionSearchItemWire? = nil, transactionSearch: Int? = nil
    ) async {
        do {
            let confirmed: ReceiptDetail
            if transaction != nil {
                confirmed = try await api.confirmImportedReceipt(confirmation.request, scope: scope, contract: receiptContract)
            } else {
                confirmed = try await withReceiptContract(request: request, requiresFX: candidate?.fx != nil) { contract in
                    try await api.confirmImportedReceipt(confirmation.request, scope: scope, contract: contract)
                }
            }
            guard isCurrent(request) else { return }
            let outcome = transaction.flatMap {
                canPickTransaction ? Self.transactionOutcome(receipt: confirmed.summary, transaction: $0) : nil
            }
            finishConfirmation(summary, clearDetail: clearDetail, adjustment: confirmation.adjustment,
                               linkOutcomeMessage: outcome, fxLink: canMatchReceipts ? confirmed.fxLink : nil)
        } catch ReceiptError.alreadySubmitted {
            guard isCurrent(request) else { return }
            finishConfirmation(summary, alreadySubmitted: true, clearDetail: clearDetail)
        } catch {
            if transaction == nil {
                if isCurrent(request), let candidate, candidate.fx != nil, ReceiptError.wrap(error) == .staleCandidate {
                    staleCandidates.insert(ReceiptForm.CandidateID(candidate))
                    selectedCandidate = nil
                    hasLinkChoice = false
                }
                recordFailure(error, summary: summary, request: request)
            } else if let transaction {
                transactionConfirmFailed(error, transaction: transaction, receiptID: summary.receiptId,
                                         request: request, search: transactionSearch)
            }
        }
    }

    private func performAttachEvidence(
        _ suggestion: ReceiptEvidenceSuggestion, request: Int, evidenceAccess: Int
    ) async {
        var refreshDetail = false
        do {
            let attached = try await api.attachReceiptEvidence(suggestion.request, scope: scope)
            guard isCurrent(request) else { return }
            if evidenceSuggestion == suggestion {
                let summary = attached.summary
                guard summary.receiptId == suggestion.sourceReceiptID, summary.status == .confirmed,
                      summary.version > suggestion.sourceVersion, summary.evidenceForReceiptId == suggestion.target.receiptId
                else { throw ReceiptError.versionConflict }
                offeredEvidence = nil
                evidenceResult = .attached
                detail = attached
                clearLinkChoices()
                receipts.removeAll { $0.receiptId == suggestion.sourceReceiptID }
            }
        } catch {
            guard isCurrent(request) else { return }
            if !APIError.isCancellation(error) {
                let wrapped = ReceiptError.wrap(error)
                refreshDetail = wrapped.requiresEvidenceConflictRefresh
                if evidenceSuggestion == suggestion {
                    if wrapped.isAccessDenial && wrapped != .forbidden {
                        publish(wrapped, request: request)
                        return
                    }
                    switch wrapped {
                    case .notFound, .disabled, .forbidden, .unsupportedContractVersion, .ambiguousAuth, .rejected:
                        offeredEvidence = nil
                    default:
                        break
                    }
                    evidenceResult = .failed(wrapped)
                }
                if refreshDetail {
                    // A plain Save must wait for the current source version and bank candidates.
                    offeredEvidence = nil
                    detail = nil
                    clearLinkChoices()
                }
            }
        }
        await performLoad(request)
        guard refreshDetail, isCurrent(request) else { return }
        do {
            // An evidence target is known here, so the re-read must not drop below 0.74: if evidence access changed
            // since the attachment started, the re-read is dropped instead.
            let (result, _) = try await loadSelectedReceiptDetail(
                id: suggestion.sourceReceiptID, previewsEvidence: true, requiresEvidence: true,
                request: request, evidenceAccess: evidenceAccess
            )
            guard isCurrent(request) else { return }
            guard result.receipt.summary.receiptId == suggestion.sourceReceiptID else { throw ReceiptError.versionConflict }
            applySelectedDetail(result, listed: selectedReceipt)
        } catch {
            publish(error, request: request)
        }
    }

    private func transactionConfirmFailed(
        _ error: any Error, transaction: BudgetReceiptTransactionSearchItemWire, receiptID: String,
        request: Int, search: Int?
    ) {
        guard isCurrent(request), !APIError.isCancellation(error) else { return }
        let wrapped = ReceiptError.wrap(error)
        if wrapped.isAccessDenial && wrapped != .forbidden {
            publish(wrapped, request: request)
            return
        }
        guard canPickTransaction else { return }
        transactionConfirmError = wrapped
        // Hestia saved nothing: drop the refused row so it can't be picked again while the receipt stays open.
        // A refusal that outlived its result set (a new search or a closed picker) prunes nothing.
        guard wrapped == .alreadyLinked || wrapped == .staleCandidate,
              search == transactionSearchGeneration, detailID == receiptID else { return }
        refusedTransactionIDs.insert(transaction.id)
        guard case .results(let items) = transactionSearchState else { return }
        transactionSearchState = .results(items.filter { $0.id != transaction.id })
    }

    private static func transactionOutcome(
        receipt: ReceiptReviewSummary, transaction: BudgetReceiptTransactionSearchItemWire
    ) -> LocalizedStringResource {
        guard receipt.hasBankLink else { return "Waiting for the bank transaction" }
        let date = receipt.linkedTransaction?.bookingDate ?? transaction.date ?? "—"
        let amount = receipt.linkedTransaction?.amount ?? transaction.amount
        let currency = receipt.linkedTransaction?.currency ?? transaction.currency
        let display = "\(amount) \(currency)"
        return "Linked to transaction: \(date) \(display)"
    }

    private func finishConfirmation(
        _ summary: ReceiptReviewSummary, alreadySubmitted: Bool = false, clearDetail: Bool,
        adjustment: ReceiptTotalAdjustment? = nil, linkOutcomeMessage: LocalizedStringResource? = nil,
        fxLink: ReceiptFXWire? = nil
    ) {
        record(.success(summary, alreadySubmitted: alreadySubmitted, adjustment: adjustment,
                        linkOutcomeMessage: linkOutcomeMessage, fxLink: fxLink))
        receipts.removeAll { $0.receiptId == summary.receiptId }
        if clearDetail {
            cancelTransactionSearch()
            detail = nil
            detailID = nil
            clearLinkChoices()
            clearEvidence()
            confirmedReceiptID = summary.receiptId
            failure = nil
            state = .loaded
        }
    }

    private func record(_ outcome: ReceiptConfirmationOutcome) {
        outcomes.removeAll { $0.id == outcome.id }
        outcomes.append(outcome)
    }

    @discardableResult
    private func recordFailure(_ error: any Error, summary: ReceiptReviewSummary, request: Int) -> Bool {
        guard isCurrent(request), !APIError.isCancellation(error) else { return true }
        let wrapped = ReceiptError.wrap(error)
        if !wrapped.isAccessDenial { record(.failure(summary, error: wrapped)) }
        return publish(wrapped, request: request)
    }

    @discardableResult
    private func publish(_ error: any Error, request: Int) -> Bool {
        guard isCurrent(request) else { return true }
        if APIError.isCancellation(error) { return true }
        let wrapped = ReceiptError.wrap(error)
        failure = wrapped
        if wrapped.isAccessDenial {
            generation += 1
            activeTask?.cancel()
            activeTask = nil
            wipe()
            outcomes = []
            isBusy = false
            isCleared = true
            state = wrapped == .forbidden ? .forbidden : .unauthorized
            return true
        }
        state = .failed
        return false
    }

    private func isCurrent(_ request: Int) -> Bool {
        request == generation && !isCleared && !Task.isCancelled && isCurrent()
    }

    private static func isEvidenceFallback(_ error: any Error) -> Bool {
        if APIError.isCancellation(error) { return true }
        let wrapped = ReceiptError.wrap(error)
        return wrapped == .forbidden || wrapped == .unsupportedContractVersion
    }

    private func isCurrentEvidence(_ request: Int, _ access: Int) -> Bool {
        access == evidenceAccessGeneration && isCurrent(request) && canUseEvidence
    }

    private func wipe() {
        cancelGroupRetry()
        closeReceiptGroup()
        closeConfirmedGroupDiscovery()
        cancelTransactionSearch()
        listFilter = .needsAction
        receiptContract = .fx
        evidenceContractSupported = true
        transactionPickerV2ContractSupported = true
        receipts = []
        detail = nil
        detailID = nil
        clearLinkChoices()
        clearEvidence()
        confirmedReceiptID = nil
    }

    private func clearLinkChoices() {
        candidates = []
        selectedCandidate = nil
        hasLinkChoice = false
        staleCandidates = []
        refusedTransactionIDs = []
    }

    private func clearEvidence() {
        evidenceAccessGeneration += 1
        offeredEvidence = nil
        evidenceResult = .idle
    }
}
