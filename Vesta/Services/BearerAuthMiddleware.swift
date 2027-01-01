import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Receipt operations use the device token. Native budget reads also use the
/// device token (hestia authz Part C §11, `budget_native_read`), never the login
/// bearer or a cookie; other budget routes never receive either credential.
struct BearerAuthMiddleware: ClientMiddleware {
    private let session: BoundSession?
    private let receiptPairing: ReceiptPairing?
    private let receiptScope: ReceiptSessionScope?
    // Unpair can revoke after the active pairing/backend has changed.
    private let revoking: (origin: URL, credential: ReceiptDeviceToken)?
    private let budgetEnabled: @Sendable () -> Bool
    private let receiptReviewEnabled: @Sendable () -> Bool
    private let reviewScoped: Bool
    private let reviewRequiresMatch: Bool
    private let reviewTransactionPicker: Bool
    private let reviewEvidence: Bool
    private let reviewListFilter: ReceiptReviewListFilter?
    private let reviewContract: ReceiptReviewContract
    /// When set, device exchange sends this contract instead of the delegated-budget version.
    private let exchangeContractVersion: String?
    /// The origin and device credential one presence report was captured with.
    private let presence: PresenceReportTarget?

    init(session: BoundSession? = nil,
         receiptPairing: ReceiptPairing? = nil,
         receiptScope: ReceiptSessionScope? = nil,
         revoking: (origin: URL, credential: ReceiptDeviceToken)? = nil,
         budgetEnabled: @escaping @Sendable () -> Bool = { AppConfig.nativeBudgetEnabledForBuild },
         receiptReviewEnabled: @escaping @Sendable () -> Bool = { AppConfig.receiptReviewEnabledForBuild },
         reviewScoped: Bool = false,
         reviewRequiresMatch: Bool = false,
         reviewTransactionPicker: Bool = false,
         reviewEvidence: Bool = false,
         reviewListFilter: ReceiptReviewListFilter? = nil,
         reviewContract: ReceiptReviewContract = .legacy,
         exchangeContractVersion: String? = nil,
         presence: PresenceReportTarget? = nil) {
        self.session = session
        self.receiptPairing = receiptPairing
        self.receiptScope = receiptScope
        self.revoking = revoking
        self.budgetEnabled = budgetEnabled
        self.receiptReviewEnabled = receiptReviewEnabled
        self.reviewScoped = reviewScoped
        self.reviewRequiresMatch = reviewRequiresMatch
        self.reviewTransactionPicker = reviewTransactionPicker
        self.reviewEvidence = reviewEvidence
        self.reviewListFilter = reviewListFilter
        self.reviewContract = reviewContract
        self.exchangeContractVersion = exchangeContractVersion
        self.presence = presence
    }

    private static let receiptOperations: Set<String> = [
        Operations.ParseBudgetReceiptText.id, Operations.ConfirmBudgetReceipt.id,
        Operations.DeleteBudgetReceipt.id, Operations.RevokeBudgetReceiptDevice.id,
        Operations.ListBudgetReceipts.id, Operations.GetBudgetReceiptDetail.id,
        Operations.SearchBudgetReceiptDeviceTransactions.id, Operations.AttachBudgetReceiptEvidence.id,
        // The phone does not pin the OpenAPI paths for these read operations.
        "searchBudgetReceipts", "getBudgetReceiptImage",
        ReceiptDeviceGroupContract.operationID,
    ]
    private static let receiptReviewOperations: Set<String> = [
        Operations.ListBudgetReceipts.id, Operations.GetBudgetReceiptDetail.id,
        Operations.SearchBudgetReceiptDeviceTransactions.id, Operations.AttachBudgetReceiptEvidence.id,
        ReceiptDeviceGroupContract.operationID,
    ]
    private static let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
    private static let retryAfterHeader = HTTPField.Name("Retry-After")!
    private static let browserTransactionSearchPath = "/api/budget/receipts/transaction-search"
    private static let deviceTransactionSearchPath = "/api/budget/receipts/device-token/transaction-search"
    private static let attachEvidencePath = "/api/budget/receipts/attach-evidence"
    private static let receiptDetailPath = "/api/budget/receipts/detail"
    private static let receiptLinkContractVersion = "0.60.0"
    private static let receiptMultiStatusContractVersion = "0.65.0"
    private static let delegatedBudgetContractVersion = DelegatedBudgetContract.version
    /// Per-endpoint contract versions added only where newer fields/scopes require negotiation.
    private static let endpointContractVersions: [String: String] = [
        Operations.MeCapabilities.id: delegatedBudgetContractVersion,
        Operations.ExchangeNativeSession.id: delegatedBudgetContractVersion,
        Operations.GetBudgetAnalyticsTransactions.id: receiptLinkContractVersion,
        Operations.GetBudgetAnalyticsMoney.id: BudgetMoneyNotOffered.contractVersion,
        Operations.GetBudgetAnalyticsMonthlyBudget.id: BudgetForecast.contractVersion,
    ]

    /// Alarm requests use a captured session in AlarmSessionMiddleware.
    static func applyAlarmContract(to request: inout HTTPRequest, operationID: String,
                                   legacyPush: Bool) {
        switch operationID {
        case Operations.RegisterAlarmPushToken.id, Operations.UnregisterAlarmPushToken.id:
            request.headerFields[contractHeader] = legacyPush ? AlarmContract.pushVersion : AlarmContract.pushRegistrationVersion
        case Operations.AckAllAlarmEvents.id, Operations.ListAlarmEvents.id:
            request.headerFields[contractHeader] = AlarmContract.memberAccessProbeVersion
        case Operations.GetAlarmStatus.id:
            // Only adds fields. An older hestia ignores a version it doesn't know here.
            request.headerFields[contractHeader] = AlarmContract.membersVersion
        default:
            break
        }
    }
    private static let budgetReadPaths = [
        Operations.GetBudgetAnalyticsMonthlyBudget.id: "/api/budget/analytics/monthly-budget",
        Operations.GetBudgetAnalyticsTransactions.id: "/api/budget/analytics/transactions",
        Operations.GetBudgetStatus.id: "/api/budget/status",
        Operations.GetBudgetAnalyticsMonthlyBudgetCharts.id: "/api/budget/analytics/monthly-budget/charts",
        Operations.GetBudgetAnalyticsOverview.id: "/api/budget/analytics/overview",
        Operations.GetBudgetAnalyticsCategories.id: "/api/budget/analytics/categories",
        Operations.GetBudgetAnalyticsMoney.id: "/api/budget/analytics/money",
    ]

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        let path = request.path?.split(separator: "?", maxSplits: 1).first
        guard path != Self.browserTransactionSearchPath[...] else { throw ReceiptError.forbidden }
        let readsGroup = operationID == ReceiptDeviceGroupContract.operationID
        let listsGroups = reviewListFilter == .confirmedGroups
        if readsGroup || path == ReceiptDeviceGroupContract.path[...] {
            guard readsGroup, request.method == .get, path == ReceiptDeviceGroupContract.path[...],
                  request.headerFields[Self.contractHeader] == ReceiptDeviceGroupContract.version
            else { throw ReceiptError.forbidden }
        }
        if listsGroups {
            guard operationID == Operations.ListBudgetReceipts.id, request.method == .post,
                  request.path == "/api/budget/receipts/list" else { throw ReceiptError.forbidden }
        }
        let attachesEvidence = operationID == Operations.AttachBudgetReceiptEvidence.id
        let previewsEvidence = reviewEvidence && operationID == Operations.GetBudgetReceiptDetail.id
        let usesEvidence = attachesEvidence || previewsEvidence
        if usesEvidence || path == Self.attachEvidencePath[...] {
            let validRoute = attachesEvidence
                ? (request.method == .post && request.path == Self.attachEvidencePath)
                : (previewsEvidence && request.method == .get && path == Self.receiptDetailPath[...])
            let contractVersion = request.headerFields[Self.contractHeader]
            let validContract = attachesEvidence
                ? contractVersion == ReceiptDeviceEvidenceContract.version
                : (contractVersion == ReceiptDeviceEvidenceContract.candidateTextVersion
                    || contractVersion == ReceiptDeviceEvidenceContract.accountLabelVersion
                    || contractVersion == ReceiptDeviceEvidenceContract.version)
            guard reviewEvidence, validRoute, validContract else { throw ReceiptError.forbidden }
        }
        let requiresDevice = Self.receiptOperations.contains(operationID)
        let isTransactionSearch = operationID == Operations.SearchBudgetReceiptDeviceTransactions.id
        let usesPickerV2 = isTransactionSearch
            && request.headerFields[Self.contractHeader] == ReceiptTransactionSearchContract.pickerV2Version
        if isTransactionSearch {
            guard request.path == Self.deviceTransactionSearchPath,
                  usesPickerV2 || request.headerFields[Self.contractHeader] == ReceiptTransactionSearchContract.version
            else { throw ReceiptError.forbidden }
        }
        let reviewOperation = Self.receiptReviewOperations.contains(operationID)
            || (reviewScoped && operationID == Operations.ConfirmBudgetReceipt.id)
        if reviewOperation {
            guard reviewScoped, receiptScope != nil, receiptReviewEnabled() else { throw ReceiptError.forbidden }
            if isTransactionSearch || reviewTransactionPicker {
                guard reviewTransactionPicker, request.method == .post,
                      isTransactionSearch || operationID == Operations.ConfirmBudgetReceipt.id else { throw ReceiptError.forbidden }
                if !isTransactionSearch {
                    request.headerFields[Self.contractHeader] = ReceiptTransactionSearchContract.version
                }
            } else if !usesEvidence && !readsGroup {
                let usesCurrentList = operationID == Operations.ListBudgetReceipts.id
                    && (reviewListFilter == .needsAction || listsGroups)
                request.headerFields[Self.contractHeader] = usesCurrentList
                    ? Self.receiptMultiStatusContractVersion : reviewContract.rawValue
            }
        }
        if operationID == Operations.ExchangeNativeSession.id {
            request.headerFields[.cookie] = nil
            request.headerFields[.authorization] = nil
            guard request.method == .post, request.path == "/api/auth/device-token",
                  let session, session.actor != nil, !session.token.isEmpty,
                  OriginMatcher.matches(baseURL, session.origin) else { throw DeviceExchangeError.invalidSession }
            request.headerFields[.authorization] = "Bearer \(session.token)"
            let contractVersion = exchangeContractVersion ?? Self.endpointContractVersions[operationID]
            if let contractVersion {
                request.headerFields[Self.contractHeader] = contractVersion
            }
            let (response, responseBody) = try await next(request, body, baseURL)
            let status = response.status.code
            guard status == 200 else {
                let code = await Self.decodeError(Components.Schemas.AuthError.self, from: responseBody)?.error.code
                throw DeviceExchangeError.http(status: status, code: code)
            }
            return (response, responseBody)
        }
        if let readPath = Self.budgetReadPaths[operationID] {
            request.headerFields[.cookie] = nil
            request.headerFields[.authorization] = nil
            guard request.method == .get,
                  request.path?.split(separator: "?", maxSplits: 1).first.map(String.init) == readPath,
                  budgetEnabled(),
                  let device = await receiptPairing?.nativeBudgetCredential(for: baseURL, session: session),
                  budgetEnabled() else {
                throw BudgetError.forbidden
            }
            try Task.checkCancellation()
            if let receiptScope {
                guard OriginMatcher.matches(baseURL, receiptScope.origin),
                      receiptScope.matches(device, actor: session?.actor ?? device.actor) else {
                    throw CancellationError()
                }
            }
            request.headerFields[.authorization] = "Bearer \(device.credential.token)"
            if let contractVersion = Self.endpointContractVersions[operationID] {
                // Before 0.60.0, hestia ignores this header on the transactions route.
                request.headerFields[Self.contractHeader] = contractVersion
            }
            var (response, responseBody) = try await next(request, body, baseURL)
            if response.status.code == 200 {
                await confirmAccepted(device)
                return (response, responseBody)
            }
            if operationID == Operations.GetBudgetAnalyticsMoney.id, [403, 404].contains(response.status.code) {
                throw BudgetMoneyNotOffered()
            }
            var code = await Self.errorCode(in: responseBody)
            if operationID == Operations.GetBudgetAnalyticsMonthlyBudget.id {
                // An older hestia still has the month in an earlier form.
                for version in BudgetForecast.olderContractVersions
                where response.status.code == 400 && code == BudgetForecast.versionRefusal {
                    let current = await receiptPairing?.nativeBudgetCredential(for: baseURL, session: session)
                    // Checked last: the budget can be closed or turned off while the credential is looked up.
                    try Task.checkCancellation()
                    guard budgetEnabled(), current?.credential.token == device.credential.token else {
                        throw CancellationError()
                    }
                    request.headerFields[Self.contractHeader] = version
                    (response, responseBody) = try await next(request, body, baseURL)
                    if response.status.code == 200 {
                        await confirmAccepted(device)
                        return (response, responseBody)
                    }
                    code = await Self.errorCode(in: responseBody)
                }
            }
            throw BudgetError.from(status: response.status.code, code: code)
        }
        if operationID == Operations.ReportAlarmPresence.id || path == AlarmPresenceContract.path[...] {
            return try await interceptPresence(request, body: body, baseURL: baseURL, operationID: operationID, next: next)
        }
        guard requiresDevice else {
            request.headerFields[.authorization] = nil
            if let path = request.path, path == "/api/budget" || path.hasPrefix("/api/budget/") {
                request.headerFields[.cookie] = nil
            } else if let session, OriginMatcher.matches(baseURL, session.origin) {
                request.headerFields[.authorization] = "Bearer \(session.token)"
                if let contractVersion = Self.endpointContractVersions[operationID] {
                    request.headerFields[Self.contractHeader] = contractVersion
                }
            }
            return try await next(request, body, baseURL)
        }

        request.headerFields[.cookie] = nil
        request.headerFields[.authorization] = nil
        var pairedDevice: StoredReceiptDeviceToken?
        if operationID == Operations.RevokeBudgetReceiptDevice.id, let revoking {
            guard OriginMatcher.matches(baseURL, revoking.origin) else { throw ReceiptError.pairAgain }
            request.headerFields[.authorization] = "Bearer \(revoking.credential.token)"
        } else {
            let device: StoredReceiptDeviceToken?
            if reviewOperation {
                device = await receiptPairing?.receiptReviewCredential(
                    for: baseURL, session: session, enabled: receiptReviewEnabled(), requiresMatch: reviewRequiresMatch,
                    requiresTransactionSearch: reviewTransactionPicker, requiresTransactionPickerV2: usesPickerV2,
                    requiresEvidence: usesEvidence, requiresGroupDetail: readsGroup || listsGroups
                )
                guard receiptReviewEnabled(), device != nil else { throw CancellationError() }
            } else {
                device = await receiptPairing?.credential(for: baseURL, session: session)
            }
            guard let device else { throw ReceiptError.pairAgain }
            if let receiptScope {
                try Task.checkCancellation()
                guard OriginMatcher.matches(baseURL, receiptScope.origin),
                      receiptScope.matches(device, actor: session?.actor ?? device.actor) else {
                    throw CancellationError()
                }
            }
            pairedDevice = device
            request.headerFields[.authorization] = "Bearer \(device.credential.token)"
        }

        let (response, responseBody) = try await next(request, body, baseURL)
        let status = response.status.code
        guard status != 200 else {
            await confirmAccepted(pairedDevice)
            return (response, responseBody)
        }
        let retryAfter = status == 429 ? HTTPRetryAfter.delay(
            response.headerFields[Self.retryAfterHeader], now: Date(), maximum: ReceiptRateLimit.maximumRetryAfter
        ) : nil
        if status == 429, let receiptScope {
            // Record the device's deadline before a closed screen or a cancellation can discard this 429, under the
            // login this request was bound to, so a superseded login cannot touch the current one.
            if previewsEvidence {
                await receiptPairing?.recordEvidenceDetailRateLimit(retryAfter, for: receiptScope,
                                                                    sessionCommitID: session?.commitID)
            } else if readsGroup {
                await receiptPairing?.recordGroupDetailRateLimit(retryAfter, for: receiptScope,
                                                                 sessionCommitID: session?.commitID)
            }
        }

        // Accept both the pinned flat error and the nested v2 error envelope.
        let code = await Self.errorCode(in: responseBody)
        if operationID == Operations.RevokeBudgetReceiptDevice.id, revoking != nil {
            throw DeviceRevocationError.http(status: status, code: code)
        }
        var error = ReceiptError.from(status: status, code: code)
        // Keep the server's deadline so a retry waits for it instead of spending the shared quota.
        if case .rateLimited = error { error = .rateLimited(retryAfter: retryAfter) }
        // Keep an unrecognized attachment conflict distinct from a rejected (400) request.
        if attachesEvidence, status == 409, !error.requiresEvidenceConflictRefresh {
            throw ReceiptError.api(.http(status))
        }
        if receiptScope == nil, error == .expiredDeviceToken || error == .revokedDeviceToken, let pairedDevice {
            await receiptPairing?.invalidate(pairedDevice)
        }
        throw error
    }

    private static let presenceRefusals: [String: PresenceReportFailure] = [
        "auth_unauthenticated": .unauthorized, "device_token_invalid": .invalid,
        "device_token_revoked": .unauthorized, "device_token_rejected": .unauthorized,
        "auth_forbidden": .forbidden, "alarm_device_forbidden": .forbidden, "budget_forbidden": .forbidden,
        "device_token_expired": .expired,
    ]

    /// Presence uses only the device token it was bound to and no contract header (hestia #436).
    private func interceptPresence(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.cookie] = nil
        request.headerFields[.authorization] = nil
        request.headerFields[Self.contractHeader] = nil
        guard operationID == Operations.ReportAlarmPresence.id, request.method == .post,
              request.path == AlarmPresenceContract.path, let presence,
              OriginMatcher.matches(baseURL, presence.origin), !presence.credential.token.isEmpty else {
            throw PresenceReportFailure.unauthorized
        }
        request.headerFields[.authorization] = "Bearer \(presence.credential.token)"
        let (response, responseBody) = try await next(request, body, baseURL)
        switch response.status.code {
        case 200: return (response, responseBody)
        case 401, 403:
            // A proxy's bare 401 or 403 says nothing about the token: only hestia's own codes refuse it.
            throw await Self.errorCode(in: responseBody).flatMap { Self.presenceRefusals[$0] } ?? .retryable(delay: nil)
        case 400, 413, 415: throw PresenceReportFailure.rejected
        case 429:
            throw PresenceReportFailure.retryable(delay: HTTPRetryAfter.delay(
                response.headerFields[Self.retryAfterHeader], now: Date(), maximum: AlarmPresenceContract.maximumRetryAfter
            ))
        // Also a 404: the app reports only to a hestia that has the route, so it comes from a proxy or a deploy (#147).
        default: throw PresenceReportFailure.retryable(delay: nil)
        }
    }

    private func confirmAccepted(_ token: StoredReceiptDeviceToken?) async {
        guard let token, let receiptPairing else { return }
        await receiptPairing.confirmTokenAccepted(token)
    }

    private static func errorCode(in body: HTTPBody?) async -> String? {
        await decodeError(BudgetErrorEnvelope.self, from: body)?.code
    }

    private static func decodeError<Envelope: Decodable>(_ type: Envelope.Type, from body: HTTPBody?) async -> Envelope? {
        guard let body, let data = try? await Data(collecting: body, upTo: 16 * 1024) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
