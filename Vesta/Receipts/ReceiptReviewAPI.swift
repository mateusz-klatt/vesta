import Foundation

enum ReceiptReviewGate {
    static let requiredPermissions: Set<Permission> = [.budgetReceiptsAdd, .budgetReceiptsView, .budgetReceiptsEdit]

    static func isEligible(enabled: Bool, capabilities: Capabilities?) -> Bool {
        guard enabled, let capabilities else { return false }
        return requiredPermissions.isSubset(of: permissions(capabilities, delegated: false))
            || requiredPermissions.isSubset(of: permissions(capabilities, delegated: true))
    }

    static func allowsDevice(
        _ token: StoredReceiptDeviceToken?, origin: URL, actor: String?, capabilities: Capabilities?
    ) -> Bool {
        guard let actor, let token, let capabilities, token.provenance == .exchanged, token.actor == actor,
              token.owner?.isEmpty == false, token.ownerKey?.isEmpty == false, token.deviceScope != nil,
              OriginMatcher.matches(origin, token.server),
              let issued = token.issuedPermissions else { return false }
        return requiredPermissions.isSubset(of: permissions(capabilities, delegated: token.owner != actor))
            && requiredPermissions.isSubset(of: issued.compactMap(Permission.init(rawValue:)))
    }

    static func allowsMatching(_ token: StoredReceiptDeviceToken?, capabilities: Capabilities?) -> Bool {
        guard let token, let actor = token.actor, let capabilities else { return false }
        return permissions(capabilities, delegated: token.owner != actor).contains(.budgetReceiptsMatch)
            && token.issuedPermissions?.contains(Permission.budgetReceiptsMatch.rawValue) == true
    }

    static func allowsTransactionSearch(
        _ token: StoredReceiptDeviceToken?, features: ServerFeatures?, capabilities: Capabilities?
    ) -> Bool {
        features?.receiptDeviceTransactionSearch == true && allowsMatching(token, capabilities: capabilities)
    }

    static func allowsTransactionPickerV2(
        _ token: StoredReceiptDeviceToken?, features: ServerFeatures?, capabilities: Capabilities?
    ) -> Bool {
        features?.receiptDeviceTransactionPickerV2 == true
            && allowsTransactionSearch(token, features: features, capabilities: capabilities)
    }

    static func allowsEvidence(
        _ token: StoredReceiptDeviceToken?, features: ServerFeatures?, capabilities: Capabilities?
    ) -> Bool {
        guard features?.receiptDeviceEvidence == true, let token, let actor = token.actor,
              token.owner?.isEmpty == false, let capabilities else { return false }
        return allowsMatching(token, capabilities: capabilities)
            && permissions(capabilities, delegated: token.owner != actor).contains(.budgetReceiptsEdit)
            && token.issuedPermissions?.contains(Permission.budgetReceiptsEdit.rawValue) == true
    }

    static func allowsGroupPayment(
        _ token: StoredReceiptDeviceToken, features: ServerFeatures? = nil, capabilities: Capabilities?
    ) -> Bool {
        guard let actor = token.actor, token.owner?.isEmpty == false, let capabilities,
              token.issuedPermissions?.contains(Permission.budgetView.rawValue) == true else { return false }
        let budgetViewAllowed: Bool
        if token.owner != actor {
            budgetViewAllowed = (features?.supportsDelegatedBudget ?? false)
                && capabilities.delegatedBudget?.canView == true
                && capabilities.delegatedBudget?.permissions.contains(.budgetView) == true
        } else {
            budgetViewAllowed = capabilities.ownBudget?.canView == true
                && capabilities.ownBudget?.permissions.contains(.budgetView) == true
        }
        guard budgetViewAllowed else { return false }
        return allowsMatching(token, capabilities: capabilities)
    }

    private static func permissions(_ capabilities: Capabilities, delegated: Bool) -> Set<Permission> {
        if delegated {
            var combined: Set<Permission> = []
            if let receipts = capabilities.delegatedReceipts, receipts.canUse {
                combined.formUnion(receipts.permissions)
            }
            if let budget = capabilities.delegatedBudget, budget.canUseReceipts {
                combined.formUnion(budget.permissions)
            }
            return combined
        }
        guard let budget = capabilities.ownBudget, budget.canUseReceipts else { return [] }
        return budget.permissions
    }
}

enum ReceiptTransactionSearchContract {
    static let version = "0.71.0"
    static let pickerV2Version = "0.76.0"
}

enum ReceiptDeviceEvidenceContract {
    static let version = "0.74.0"
    /// Evidence-detail read from 0.82.0 also returns each candidate's masked `account_label`.
    static let accountLabelVersion = "0.82.0"
}

/// Hestia's device read limit is 30 requests per minute, so its `Retry-After` never exceeds the one-minute window.
enum ReceiptRateLimit {
    static let defaultRetryAfter: TimeInterval = 60
    static let maximumRetryAfter: TimeInterval = 120
}

/// The cooldowns after a 429 on one detail read, one per device session. `ReceiptPairing` (owned by `AppState` and
/// shared with the API client) holds one set for the 0.74 receipt detail and one for receipt groups, and a 429 is recorded where the response is first mapped, before any stale-screen
/// or cancellation filtering, so closing and reopening Receipts cannot retry before hestia's deadline. Entries are
/// keyed by the full receipt scope plus the login's commit ID and read and written by exact key, so a late 429 from a
/// superseded login or credential lands under its own dead key and never moves, clears or lends a deadline to the
/// current one. Expired entries are evicted on access, the map is bounded, and sign-out, session resets and unpairing
/// clear it.
@MainActor
final class ReceiptDetailCooldown {
    static let maximumEntries = 8

    private struct Key: Equatable {
        let scope: ReceiptSessionScope
        let sessionCommitID: UUID?
    }

    private let now: @MainActor () -> ContinuousClock.Instant
    private var deadlines: [(key: Key, deadline: ContinuousClock.Instant)] = []
    private var recordSequence: UInt64 = 0
    private var recorded: [(key: Key, sequence: UInt64)] = []

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Monotonic token updated whenever `record(_:for:sessionCommitID:)` is called for this device session,
    /// including zero or already-expired deadlines, so callers can tell whether the API boundary already recorded a 429.
    func recordGeneration(for scope: ReceiptSessionScope, sessionCommitID: UUID?) -> UInt64 {
        let key = Key(scope: scope, sessionCommitID: sessionCommitID)
        return recorded.first(where: { $0.key == key })?.sequence ?? 0
    }

    /// The remaining duration and active deadline for this device session from a single clock read.
    func active(
        for scope: ReceiptSessionScope, sessionCommitID: UUID?
    ) -> (remaining: TimeInterval, deadline: ContinuousClock.Instant)? {
        let current = now()
        evictExpired(at: current)
        let key = Key(scope: scope, sessionCommitID: sessionCommitID)
        guard let deadline = deadlines.first(where: { $0.key == key })?.deadline else { return nil }
        let parts = current.duration(to: deadline).components
        return (TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18, deadline)
    }

    /// The time left before this device session may request that detail again, or nil when it may request it now.
    func remaining(for scope: ReceiptSessionScope, sessionCommitID: UUID?) -> TimeInterval? {
        active(for: scope, sessionCommitID: sessionCommitID)?.remaining
    }

    /// Current instant on this cooldown's clock (shared with `record` and `remaining`).
    func currentInstant() -> ContinuousClock.Instant { now() }

    /// Records hestia's `Retry-After` (60 s when missing, at most 120 s) for this device session only.
    /// Monotonic for active entries so an overlapping shorter/zero 429 never shortens or evicts a live cooldown.
    func record(_ retryAfter: TimeInterval?, for scope: ReceiptSessionScope, sessionCommitID: UUID?) {
        let delay = min(max(0, retryAfter ?? ReceiptRateLimit.defaultRetryAfter), ReceiptRateLimit.maximumRetryAfter)
        let current = now()
        evictExpired(at: current)
        let key = Key(scope: scope, sessionCommitID: sessionCommitID)
        recordSequence &+= 1
        recorded.removeAll { $0.key == key }
        recorded.append((key, recordSequence))
        if recorded.count > Self.maximumEntries { recorded.removeFirst(recorded.count - Self.maximumEntries) }
        let candidate = current.advanced(by: .seconds(delay))
        if let existing = deadlines.first(where: { $0.key == key })?.deadline, existing >= candidate { return }
        guard candidate > current else { return }
        deadlines.removeAll { $0.key == key }
        deadlines.append((key, candidate))
        if deadlines.count > Self.maximumEntries { deadlines.removeFirst(deadlines.count - Self.maximumEntries) }
    }

    func clear() {
        deadlines = []
        recorded = []
    }

    private func evictExpired(at instant: ContinuousClock.Instant) {
        deadlines.removeAll { $0.deadline <= instant }
    }
}

enum ReceiptReviewContract: String, Sendable {
    case legacy = "0.60.0"
    case fx = "0.70.0"
}

typealias ReceiptListPage = Components.Schemas.BudgetReceiptListResult
typealias ReceiptDetailResult = Components.Schemas.BudgetReceiptDetailResult
typealias ReceiptEvidenceTarget = Components.Schemas.BudgetReceiptEvidenceTarget
typealias ReceiptEvidenceRequest = Components.Schemas.BudgetReceiptAttachEvidenceRequest

enum ReceiptReviewListFilter: Equatable, Sendable {
    case needsAction, imported, confirmedGroups
}

// Hestia binds the opaque cursor to the filters that produced it.
struct ReceiptReviewCursor: Sendable {
    let value: String
    let filter: ReceiptReviewListFilter
}

struct ReceiptReviewPage: Sendable {
    let receipts: [ReceiptReviewSummary]
    var nextCursor: ReceiptReviewCursor? = nil
}

protocol ReceiptReviewAPI: Sendable {
    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage
    func receiptDetail(id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract) async throws -> ReceiptDetailResult
    func receiptDetailForEvidence(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDetailResult
    func receiptGroupDetail(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail
    func attachReceiptEvidence(_ request: ReceiptEvidenceRequest, scope: ReceiptSessionScope) async throws -> ReceiptDetail
    func searchReceiptTransactions(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope: ReceiptSessionScope
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult
    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail
}

extension ReceiptReviewAPI {
    func receiptGroupDetail(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail {
        throw ReceiptError.forbidden
    }

    func receiptDetailForEvidence(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDetailResult {
        throw ReceiptError.forbidden
    }

    func attachReceiptEvidence(_ request: ReceiptEvidenceRequest, scope: ReceiptSessionScope) async throws -> ReceiptDetail {
        throw ReceiptError.forbidden
    }

    func searchReceiptTransactions(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope: ReceiptSessionScope
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult {
        throw ReceiptError.forbidden
    }
}

struct SessionBoundReceiptReviewAPI: ReceiptReviewAPI {
    let api: any ReceiptReviewAPI
    let scope: ReceiptSessionScope
    let isCurrent: @MainActor @Sendable () -> Bool
    let onDenial: @MainActor @Sendable (ReceiptError) -> Bool
    var allowsEvidence: @MainActor @Sendable () -> Bool = { false }
    var allowsGroupDetail: @MainActor @Sendable () -> Bool = { false }

    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope requested: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        let groups = firstPageFilter == .confirmedGroups
        if let cursor, (cursor.filter == .confirmedGroups) != groups { throw CancellationError() }
        return try await run(requested, localForbidden: groups, allowsFeature: groups ? allowsGroupDetail : nil) {
            try await api.listReviewReceipts(cursor: cursor, firstPageFilter: firstPageFilter, scope: scope)
        }
    }

    func receiptDetail(
        id: String, scope requested: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetailResult {
        try await run(requested) { try await api.receiptDetail(id: id, scope: scope, contract: contract) }
    }

    func receiptDetailForEvidence(id: String, scope requested: ReceiptSessionScope) async throws -> ReceiptDetailResult {
        try await run(requested, localForbidden: true, allowsFeature: allowsEvidence) {
            try await api.receiptDetailForEvidence(id: id, scope: scope)
        }
    }

    func receiptGroupDetail(id: String, scope requested: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail {
        try await run(requested, localForbidden: true, allowsFeature: allowsGroupDetail) {
            try await api.receiptGroupDetail(id: id, scope: scope)
        }
    }

    func attachReceiptEvidence(
        _ request: ReceiptEvidenceRequest, scope requested: ReceiptSessionScope
    ) async throws -> ReceiptDetail {
        try await run(requested, localForbidden: true, allowsFeature: allowsEvidence) {
            try await api.attachReceiptEvidence(request, scope: scope)
        }
    }

    func searchReceiptTransactions(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope requested: ReceiptSessionScope
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult {
        try await run(requested, localForbidden: true) {
            try await api.searchReceiptTransactions(request, scope: scope)
        }
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope requested: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        try await run(requested, localForbidden: request.link?.transactionId != nil) {
            try await api.confirmImportedReceipt(request, scope: scope, contract: contract)
        }
    }

    private func run<Value: Sendable>(
        _ requested: ReceiptSessionScope,
        localForbidden: Bool = false,
        allowsFeature: (@MainActor @Sendable () -> Bool)? = nil,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        guard requested == scope, await canContinue(allowsFeature) else { throw CancellationError() }
        try Task.checkCancellation()
        do {
            let value = try await operation()
            try Task.checkCancellation()
            guard await canContinue(allowsFeature), !Task.isCancelled else { throw CancellationError() }
            return value
        } catch {
            if APIError.isCancellation(error) { throw CancellationError() }
            guard await canContinue(allowsFeature), !Task.isCancelled else { throw CancellationError() }
            let error = ReceiptError.wrap(error)
            // A 403 from an optional review action leaves other confirmation choices open.
            if error.isAccessDenial, !(localForbidden && error == .forbidden) {
                guard await handleDenial(error, allowsFeature: allowsFeature) else { throw CancellationError() }
            }
            throw error
        }
    }

    @MainActor
    private func canContinue(_ allowsFeature: (@MainActor @Sendable () -> Bool)?) -> Bool {
        isCurrent() && allowsFeature?() != false
    }

    @MainActor
    private func handleDenial(_ error: ReceiptError, allowsFeature: (@MainActor @Sendable () -> Bool)?) -> Bool {
        !Task.isCancelled && canContinue(allowsFeature) && onDenial(error)
    }
}

extension ReceiptError {
    var requiresEvidenceConflictRefresh: Bool {
        switch self {
        case .versionConflict, .staleCandidate, .alreadyLinked, .alreadySubmitted,
             .rejected("budget_requires_sqlite_users"), .api(.http(409)):
            true
        default:
            false
        }
    }

    var reviewMessage: LocalizedStringResource {
        self == .staleCandidate ? "This match changed. Open the receipt again to choose a transaction." : message
    }

    var evidenceReviewMessage: LocalizedStringResource {
        switch self {
        case .forbidden:
            "You don’t have permission to attach payment evidence."
        case .notFound, .disabled:
            "This receipt or suggested target is no longer available."
        case .versionConflict, .staleCandidate, .alreadyLinked, .alreadySubmitted:
            "This evidence suggestion changed or the receipt was already attached."
        case .rejected, .ambiguousAuth, .unsupportedContractVersion, .api(.http(409)):
            "This receipt could not be attached as payment evidence."
        default:
            reviewMessage
        }
    }

    var isAccessDenial: Bool {
        switch self {
        case .forbidden, .pairAgain, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken: true
        case .api(.unauthorized): true
        default: false
        }
    }

    var reviewCode: String {
        switch self {
        case .photoUnavailable: "photo_unavailable"
        case .noReadableText: "no_readable_text"
        case .disabled: "budget_receipts_disabled"
        case .notFound: "not_found"
        case .forbidden: "forbidden"
        case .pairAgain: "pair_again"
        case .expiredDeviceToken: "device_token_expired"
        case .revokedDeviceToken: "device_token_revoked"
        case .invalidDeviceToken: "device_token_invalid"
        case .ambiguousAuth: "budget_auth_ambiguous"
        case .rateLimited: "rate_limited"
        case .draftQuota: "budget_receipt_quota_exceeded"
        case .tooLarge: "too_large"
        case .versionConflict: "budget_receipt_conflict"
        case .alreadyLinked: "budget_receipt_tx_already_linked"
        case .alreadySubmitted: "already_submitted"
        case .staleCandidate: "budget_receipt_stale_source"
        case .invalidTotal: "incomplete_receipt"
        case .totalMismatch: "budget_receipt_total_mismatch"
        case .redactedLinesEditBlocked: "budget_receipt_redacted_lines_edit_blocked"
        case .deviceLimit: "device_token_limit_reached"
        case .unsupportedContractVersion: "budget_receipt_contract_version_invalid"
        case .rejected(let code): code
        case .unavailable: "unavailable"
        case .api(.unauthorized): "unauthorized"
        case .api(let error): error.technical ?? "request_failed"
        }
    }
}
