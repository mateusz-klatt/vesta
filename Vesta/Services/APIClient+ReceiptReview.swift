import OpenAPIRuntime

extension APIClient: ReceiptReviewAPI {
    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        let groups = firstPageFilter == .confirmedGroups
        if let cursor, (cursor.filter == .confirmedGroups) != groups { throw CancellationError() }
        let filter = cursor?.filter ?? firstPageFilter
        return try await review(scope, listFilter: filter) { client in
            let body: Components.Schemas.BudgetReceiptListRequest = switch filter {
            case .needsAction:
                .init(cursor: cursor?.value, statuses: ["imported", "needs_review", "draft"])
            case .imported:
                .init(cursor: cursor?.value, status: "imported")
            case .confirmedGroups:
                .init(cursor: cursor?.value, linked: true, status: "confirmed")
            }
            let page = try await client.listBudgetReceipts(.init(body: .json(body))).ok.body.json
            return ReceiptReviewPage(
                receipts: page.receipts,
                nextCursor: page.nextCursor.map { ReceiptReviewCursor(value: $0, filter: filter) }
            )
        }
    }

    func receiptDetail(
        id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetailResult {
        try await review(scope, contract: contract) { client in
            let input = Operations.GetBudgetReceiptDetail.Input(query: .init(receiptId: id))
            return try await client.getBudgetReceiptDetail(input).ok.body.json
        }
    }

    func receiptDetailForEvidence(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDetailResult {
        // Retry once per older tier only on unsupportedContractVersion; never downgrade on 429 or other errors.
        let tiers = [
            ReceiptDeviceEvidenceContract.candidateTextVersion,
            ReceiptDeviceEvidenceContract.accountLabelVersion,
            ReceiptDeviceEvidenceContract.version,
        ]
        for (index, version) in tiers.enumerated() {
            do {
                return try await receiptDetailForEvidence(id: id, scope: scope, contractVersion: version)
            } catch ReceiptError.unsupportedContractVersion where index + 1 < tiers.count {
                try Task.checkCancellation()
                continue
            }
        }
        preconditionFailure("Evidence contract fallback tiers must not be empty")
    }

    private func receiptDetailForEvidence(
        id: String, scope: ReceiptSessionScope, contractVersion: String
    ) async throws -> ReceiptDetailResult {
        try await review(scope, requiresEvidence: true) { client in
            let input = Operations.GetBudgetReceiptDetail.Input(
                query: .init(receiptId: id), headers: .init(xHestiaContractVersion: contractVersion)
            )
            return try await client.getBudgetReceiptDetail(input).ok.body.json
        }
    }

    func attachReceiptEvidence(
        _ request: ReceiptEvidenceRequest, scope: ReceiptSessionScope
    ) async throws -> ReceiptDetail {
        try await review(scope, requiresEvidence: true) { client in
            let input = Operations.AttachBudgetReceiptEvidence.Input(
                headers: .init(xHestiaContractVersion: ReceiptDeviceEvidenceContract.version), body: .json(request)
            )
            let result = try await client.attachBudgetReceiptEvidence(input).ok.body.json
            guard result.ok else { throw ReceiptError.api(.unexpected("Expected an attached receipt")) }
            return result.receipt
        }
    }

    func searchReceiptTransactions(
        _ request: Components.Schemas.BudgetReceiptTransactionSearchRequest, scope: ReceiptSessionScope
    ) async throws -> Components.Schemas.BudgetReceiptTransactionSearchResult {
        let requestsPickerV2 = request.sort != nil || request.includeLinked != nil
        let usesPickerV2 = if requestsPickerV2 {
            await currentReceiptReviewScope(transactionPickerV2: true) == scope
        } else {
            false
        }
        var body = request
        if !usesPickerV2 {
            // Cursors bind to both the selected contract and the search options.
            if requestsPickerV2, request.cursor != nil { throw CancellationError() }
            body.sort = nil
            body.includeLinked = nil
        }
        return try await review(scope, transactionPicker: true, transactionPickerV2: usesPickerV2) { client in
            let headers = Operations.SearchBudgetReceiptDeviceTransactions.Input.Headers(
                xHestiaContractVersion: usesPickerV2 ? ReceiptTransactionSearchContract.pickerV2Version
                    : ReceiptTransactionSearchContract.version
            )
            return try await client.searchBudgetReceiptDeviceTransactions(.init(headers: headers, body: .json(body))).ok.body.json
        }
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        try await review(scope, requiresMatch: request.link != nil,
                         transactionPicker: request.link?.transactionId != nil, contract: contract) { client in
            try await client.confirmBudgetReceipt(.init(body: .json(request))).ok.body.json.receipt
        }
    }

    private func review<Value: Sendable>(
        _ scope: ReceiptSessionScope,
        requiresMatch: Bool = false,
        transactionPicker: Bool = false,
        transactionPickerV2: Bool = false,
        requiresEvidence: Bool = false,
        listFilter: ReceiptReviewListFilter? = nil,
        contract: ReceiptReviewContract = .legacy,
        _ operation: (Client) async throws -> Value
    ) async throws -> Value {
        guard receiptReviewEnabled() else { throw ReceiptError.forbidden }
        let requiresGroupDetail = listFilter == .confirmedGroups
        let client = requestReceiptReviewClient(scope: scope, requiresMatch: requiresMatch,
                                                transactionPicker: transactionPicker, requiresEvidence: requiresEvidence,
                                                listFilter: listFilter, contract: contract)
        do {
            try Task.checkCancellation()
            guard await currentReceiptReviewScope(requiresMatch: requiresMatch, transactionPicker: transactionPicker,
                                                  transactionPickerV2: transactionPickerV2, requiresEvidence: requiresEvidence,
                                                  requiresGroupDetail: requiresGroupDetail)
                == scope else { throw CancellationError() }
            let value = try await operation(client)
            try Task.checkCancellation()
            guard await currentReceiptReviewScope(transactionPicker: transactionPicker,
                                                  transactionPickerV2: transactionPickerV2, requiresEvidence: requiresEvidence,
                                                  requiresGroupDetail: requiresGroupDetail)
                == scope,
                  !Task.isCancelled else { throw CancellationError() }
            return value
        } catch {
            if APIError.isCancellation(error) { throw CancellationError() }
            guard await currentReceiptReviewScope(requiresMatch: requiresMatch, transactionPicker: transactionPicker,
                                                  transactionPickerV2: transactionPickerV2, requiresEvidence: requiresEvidence,
                                                  requiresGroupDetail: requiresGroupDetail)
                == scope,
                  !Task.isCancelled
            else { throw CancellationError() }
            throw ReceiptError.wrap(error)
        }
    }
}
