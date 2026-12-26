import SwiftUI

struct ReceiptReviewView: View {
    @Environment(\.dismiss) private var dismiss
    let store: ReceiptReviewStore
    var onClose: () -> Void = {}
    @State private var shownReceipt: ReceiptReviewSummary?
    @State private var showsConfirmedGroups = false

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background)
                .navigationTitle("Receipts")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            onClose()
                            store.clear()
                            dismiss()
                        }
                    }
                    if store.isBusy {
                        ToolbarItem(placement: .primaryAction) { ProgressView() }
                    }
                }
                .task { await store.load() }
                .navigationDestination(item: $shownReceipt) { receipt in
                    ReceiptReviewDetailView(store: store, summary: receipt)
                }
                .navigationDestination(isPresented: $showsConfirmedGroups) {
                    ConfirmedReceiptGroupsView(store: store)
                }
        }
        .privacySensitive()
        .onChange(of: showsConfirmedGroups) { _, isShown in
            if !isShown { store.closeConfirmedGroupDiscovery() }
        }
        .onChange(of: store.canDiscoverReceiptGroups) { _, canDiscover in
            if !canDiscover { showsConfirmedGroups = false }
        }
        .onDisappear {
            onClose()
            store.clear()
        }
    }

    @ViewBuilder private var content: some View {
        switch store.state {
        case .loading where store.receipts.isEmpty:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded, .loading, .failed:
            list
        case .unauthorized:
            ReceiptReviewErrorView(error: store.failure ?? .api(.unauthorized))
        case .forbidden:
            ReceiptReviewErrorView(error: .forbidden)
        }
    }

    private var list: some View {
        List {
            if store.canDiscoverReceiptGroups {
                Button {
                    showsConfirmedGroups = true
                } label: {
                    Label("Receipt groups", systemImage: "link")
                }
                .disabled(store.isBusy)
            }
            if store.evidenceState == .attached {
                Section { EvidenceAttachedLabel() }
            }
            if let failure = store.failure {
                Section {
                    ReceiptReviewErrorView(error: failure) { Task { await store.load() } }
                }
            }
            if store.receipts.isEmpty, !store.isBusy {
                ContentUnavailableView("No receipts to review", systemImage: "tray")
                    .listRowBackground(Color.clear)
            }
            ForEach(store.groups) { group in
                Section {
                    ForEach(group.receipts) { receipt in
                        Button {
                            shownReceipt = receipt
                            Task { await store.select(receipt) }
                        } label: {
                            ReceiptReviewRow(receipt: receipt, group: store.groupBadge(for: receipt))
                                // The whole row is the tap target, not just its text: a plain-style
                                // button only hit-tests its label, so the Spacer would be a dead zone.
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("receipts.row")
                        .disabled(store.isBusy)
                    }
                } header: {
                    HStack {
                        if let name = group.name { Text(verbatim: name) }
                        else { Text("Unknown merchant") }
                        Spacer()
                        if let title = group.bulkConfirmationTitle {
                            Button {
                                Task { await store.confirmMerchant(group) }
                            } label: {
                                Text(title)
                            }
                            .font(.caption)
                            .disabled(store.isBusy)
                        }
                    }
                }
            }
            if !store.outcomes.isEmpty {
                Section("Receipts") {
                    ForEach(store.outcomes) { outcome in
                        ReceiptConfirmationOutcomeRow(outcome: outcome, showsFX: store.canMatchReceipts)
                    }
                }
            }
        }
        .refreshable { await store.load() }
    }
}

private struct ConfirmedReceiptGroupsView: View {
    let store: ReceiptReviewStore
    @State private var selectedReceiptID: String?

    private var receiptSelection: Binding<String?> {
        Binding(get: { selectedReceiptID }, set: { newValue in
            let previous = selectedReceiptID
            selectedReceiptID = newValue
            if newValue == nil, let previous { store.closeConfirmedGroupSelection(receiptID: previous) }
        })
    }

    var body: some View {
        List {
            if store.canDiscoverReceiptGroups {
                discoveryStatus
                ForEach(store.confirmedGroupReceipts, id: \.receiptId) { receipt in
                    Button {
                        if store.selectConfirmedGroupReceipt(id: receipt.receiptId) {
                            selectedReceiptID = receipt.receiptId
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            if let name = receipt.shopNameForDisplay { Text(verbatim: name) }
                            else { Text("Unknown merchant") }
                            ReceiptReviewRow(receipt: receipt, group: store.groupBadge(for: receipt))
                        }
                        // The whole row is the tap target, not just its text: a plain-style
                        // button only hit-tests its label, so the Spacer would be a dead zone.
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isBusy || store.isRefreshingConfirmedGroups)
                }
                paginationControls
            }
        }
        .navigationTitle("Receipt groups")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: receiptSelection) { receiptID in
            if store.canDiscoverReceiptGroups, store.isShowingConfirmedGroupReceipt,
               let receipt = store.detail?.summary, receipt.receiptId == receiptID {
                ReceiptReviewDetailView(store: store, summary: receipt, fromGroupDiscovery: true)
            }
        }
        .onChange(of: store.isShowingConfirmedGroupReceipt) { _, isShowing in
            if !isShowing { selectedReceiptID = nil }
        }
        .privacySensitive()
        .task {
            if store.confirmedGroupListState == .idle { await store.loadConfirmedGroupReceipts() }
        }
        .refreshable { await store.loadConfirmedGroupReceipts() }
    }

    @ViewBuilder private var discoveryStatus: some View {
        let isEmpty = store.confirmedGroupReceipts.isEmpty && !store.hasMoreConfirmedGroupReceipts
        if store.isRefreshingConfirmedGroups {
            if isEmpty { ProgressView().frame(maxWidth: .infinity) }
        } else {
            switch store.confirmedGroupListState {
            case .idle:
                Button("Try again") { Task { await store.loadConfirmedGroupReceipts() } }
            case .loaded where isEmpty:
                ContentUnavailableView("No receipt groups found", systemImage: "tray")
            case .denied(let failure):
                ContentUnavailableView {
                    Label("Receipt group unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    if let message = failure.message { Text(message) }
                }
            case .unavailable where isEmpty:
                ContentUnavailableView {
                    Label("Receipt group unavailable", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try again") { Task { await store.loadConfirmedGroupReceipts() } }
                }
            case .unavailable:
                WarningLabel(text: Text("Receipt group unavailable"))
                Button("Try again") { Task { await store.loadConfirmedGroupReceipts() } }
            case .loaded, .paginationFailed:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var paginationControls: some View {
        if store.hasMoreConfirmedGroupReceipts, !store.isRefreshingConfirmedGroups {
            if store.isLoadingConfirmedGroups {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                let retry = store.confirmedGroupListState == .paginationFailed
                if retry {
                    WarningLabel(text: Text("Receipt group unavailable"))
                }
                Button {
                    Task { await store.loadMoreConfirmedGroupReceipts() }
                } label: {
                    if retry { Text("Try again") } else { Text("Load more") }
                }
            }
        }
    }
}

extension ReceiptReviewSummary.StatusPayload {
    var reviewBadge: LocalizedStringResource {
        switch self {
        case .imported: "Imported"
        case .needsReview: "Needs review"
        case .draft: "Draft"
        case .confirmed: "Receipt saved"
        case .unknown: "Unknown"
        }
    }

    var requiresWebReview: Bool { self == .draft || self == .needsReview }
}

private struct ReceiptReviewStatusBadge: View {
    let status: ReceiptReviewSummary.StatusPayload

    var body: some View {
        Text(status.reviewBadge)
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.thinMaterial, in: Capsule())
    }
}

/// List rows tint a label's icon with the text shade, so the icon sets the accent itself.
private struct WarningLabel: View {
    let text: Text

    var body: some View {
        Label { text } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.accent) }
    }
}

private struct EvidenceAttachedLabel: View {
    var body: some View {
        Label {
            Text("Payment evidence attached")
        } icon: {
            Image(systemName: "checkmark.circle").foregroundStyle(Theme.accent)
        }
    }
}

private struct ReceiptGroupBadge: View {
    let group: ReceiptDeviceGroupReference

    var body: some View {
        HStack(spacing: 8) {
            Label("In group", systemImage: "link")
            Label {
                Text(group.memberCount, format: .number)
            } icon: {
                Image(systemName: "doc.on.doc")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Receipts")
            .accessibilityValue(Text(group.memberCount, format: .number))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(Theme.accentText)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Theme.accent.opacity(0.12), in: Capsule())
    }
}

private struct ReceiptReviewRow: View {
    @Environment(\.locale) private var locale
    let receipt: ReceiptReviewSummary
    var group: ReceiptDeviceGroupReference?

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                ReceiptReviewStatusBadge(status: receipt.status)
                if let group { ReceiptGroupBadge(group: group) }
                if let date = receipt.receiptDate ?? receipt.dueDate {
                    Text(verbatim: date).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                if let number = receipt.invoiceNumber {
                    Text(verbatim: number).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                ReceiptHints(gatewayStatus: receipt.gatewayStatus, payeeHost: receipt.payeeHost,
                             hasDocument: receipt.hasDocument)
                ReceiptLinkIndicator(transaction: receipt.linkedTransaction)
            }
            Spacer()
            if let amount = receipt.totalAmount {
                Text(verbatim: amountText(amount, currency: receipt.currency))
                    .font(.subheadline.weight(.medium))
            }
        }
        .foregroundStyle(Theme.textPrimary)
    }

    private func amountText(_ amount: String, currency: String?) -> String {
        guard let currency, let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")) else {
            return [amount, currency].compactMap { $0 }.joined(separator: " ")
        }
        return value.formatted(.currency(code: currency).locale(locale))
    }
}

struct ReceiptLinkIndicator: View {
    let transaction: BudgetReceiptLinkedTransactionWire?

    var accessibilityDetails: String? {
        guard let transaction else { return nil }
        let amount = [transaction.amount, transaction.currency].compactMap { $0 }.joined(separator: " ")
        let details = [transaction.bookingDate ?? "", amount].filter { !$0.isEmpty }.joined(separator: " · ")
        return details.isEmpty ? nil : details
    }

    var text: String? {
        guard transaction != nil else { return nil }
        guard let details = accessibilityDetails else { return "🏦" }
        return "🏦 \(details)"
    }

    var body: some View {
        if let text {
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Linked transaction")
                .accessibilityValue(Text(verbatim: accessibilityDetails ?? ""))
        }
    }
}

struct ReceiptFXBreakdown: View {
    let fx: ReceiptFXWire

    var receiptAmount: String { fx.receiptAmountDisplay }
    var bookedAmount: String { fx.bookedAmountDisplay }
    var quotedRateAndDate: String? { fx.quotedRateAndDateDisplay }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Receipt amount", value: receiptAmount)
            LabeledContent("Booked amount", value: bookedAmount)
            if let quotedRateAndDate {
                LabeledContent("NBP rate", value: quotedRateAndDate)
            }
        }
        .font(.caption)
        .foregroundStyle(Theme.textSecondary)
    }
}

private struct ReceiptReviewDetailView: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let store: ReceiptReviewStore
    let summary: ReceiptReviewSummary
    var fromGroupDiscovery = false
    @State private var showsTransactionPicker = false
    @State private var showsReceiptGroup = false
    @State private var evidenceToConfirm: ReceiptEvidenceSuggestion?
    @State private var inspectedCandidate: ReceiptCandidateLabels.Row?

    private var showsEvidenceConfirmation: Binding<Bool> {
        Binding(
            get: { evidenceToConfirm != nil },
            set: { if !$0 { evidenceToConfirm = nil } }
        )
    }

    private var currentDetail: ReceiptDetail? {
        if fromGroupDiscovery && (!store.canDiscoverReceiptGroups || !store.isShowingConfirmedGroupReceipt) { return nil }
        guard let detail = store.detail, detail.summary.receiptId == summary.receiptId else { return nil }
        return detail
    }

    private var displayedShopName: String? {
        (currentDetail?.summary ?? (fromGroupDiscovery ? nil : summary))?.shopNameForDisplay
    }

    private var canPresentReceiptGroup: Bool {
        store.canOpenReceiptGroup && !store.isBusy && !store.isLoadingReceiptGroup
            && !showsReceiptGroup && !showsTransactionPicker
    }

    var body: some View {
        List {
            if let currentDetail {
                let detail = currentDetail.summary
                Section("Receipt") {
                    ReceiptReviewStatusBadge(status: detail.status)
                    if let shop = detail.shopNameForDisplay { LabeledContent("Shop", value: shop) }
                    if let date = detail.receiptDate ?? detail.dueDate { LabeledContent("Date", value: date) }
                    if let total = detail.totalAmount {
                        LabeledContent("Total", value: [total, detail.currency].compactMap { $0 }.joined(separator: " "))
                    }
                    if let number = detail.invoiceNumber { LabeledContent("Receipt", value: number) }
                    ReceiptHints(gatewayStatus: detail.gatewayStatus, payeeHost: detail.payeeHost,
                                 hasDocument: detail.hasDocument)
                    ReceiptLinkIndicator(transaction: detail.linkedTransaction)
                    if store.canMatchReceipts, let fx = currentDetail.fxLink {
                        ReceiptFXBreakdown(fx: fx)
                    }
                    if let group = store.groupBadge(for: detail) {
                        Button {
                            guard canPresentReceiptGroup else { return }
                            showsReceiptGroup = true
                        } label: {
                            ReceiptGroupBadge(group: group)
                        }
                        .disabled(!canPresentReceiptGroup)
                    }
                }
                if store.canEditSelectedReceipt {
                    confirmationSections
                } else if detail.status.requiresWebReview || (summary.status.requiresWebReview && detail.status == .imported) {
                    Text("Finish this receipt on the web.")
                        .foregroundStyle(Theme.textSecondary)
                }
            } else if store.isBusy {
                ProgressView().frame(maxWidth: .infinity)
            }
            if !fromGroupDiscovery { evidenceStatus }
            if !fromGroupDiscovery, let failure = store.failure {
                Section {
                    Text(failure.reviewMessage).foregroundStyle(Theme.textSecondary)
                    Text(verbatim: failure.reviewCode).font(.caption).foregroundStyle(Theme.textSecondary)
                    if failure.canRetryReviewDetail {
                        Button("Try again") { Task { await store.select(summary) } }
                            .disabled(store.isBusy)
                    }
                }
            }
        }
        .accessibilityIdentifier("receipts.detail")
        .navigationTitle(displayedShopName.map { Text(verbatim: $0) } ?? Text("Receipt"))
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .alert("Attach this receipt as payment evidence?", isPresented: showsEvidenceConfirmation,
               presenting: evidenceToConfirm) { suggestion in
            Button("Attach as evidence") { Task { await store.attachEvidence(suggestion) } }
            Button("Cancel", role: .cancel) { }
        }
        .onChange(of: store.evidenceSuggestion) { _, suggestion in
            if evidenceToConfirm != suggestion { evidenceToConfirm = nil }
        }
        .sheet(isPresented: $showsTransactionPicker, onDismiss: dismissIfConfirmed) {
            ReceiptTransactionPickerView(store: store)
        }
        .sheet(isPresented: $showsReceiptGroup, onDismiss: {
            if store.detailID == summary.receiptId { store.closeReceiptGroup() }
        }) {
            ReceiptGroupSheet(store: store, receiptID: summary.receiptId)
        }
        .sheet(item: $inspectedCandidate) { row in
            ReceiptCandidateDetailSheet(row: row)
        }
        .onChange(of: store.canPickTransaction) { _, canPick in
            if !canPick && store.confirmedReceiptID != summary.receiptId {
                showsTransactionPicker = false
            }
        }
        .onChange(of: store.confirmedReceiptID) { _, _ in dismissIfConfirmed() }
    }

    private func dismissIfConfirmed() {
        guard store.confirmedReceiptID == summary.receiptId else { return }
        inspectedCandidate = nil
        if showsTransactionPicker {
            showsTransactionPicker = false
        } else {
            dismiss()
        }
    }

    @ViewBuilder private var confirmationSections: some View {
        Section("Transaction") {
            if store.canMatchReceipts {
                ForEach(store.candidateRows, id: \.candidate) { row in
                    HStack(alignment: .center, spacing: 12) {
                        Button { store.selectCandidate(row.candidate) } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: row.headline)
                                    if let fx = row.candidate.fx {
                                        ReceiptFXBreakdown(fx: fx)
                                        if fx.conflicting {
                                            Text("Conflicting conversion evidence")
                                                .font(.caption.bold()).foregroundStyle(Theme.textSecondary)
                                        }
                                    } else {
                                        Text(verbatim: "\(row.candidate.displayAmount) \(row.candidate.currency)")
                                            .font(.caption).foregroundStyle(Theme.textSecondary)
                                    }
                                    ForEach(row.bankTexts.lines, id: \.self) { line in
                                        Text(verbatim: ReceiptCandidateLabels.bidiIsolated(line))
                                            .font(.caption)
                                            .foregroundStyle(Theme.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if store.selectedCandidate == ReceiptForm.CandidateID(row.candidate) {
                                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                }
                            }
                            // The whole row is the tap target, not just its text: a plain-style
                            // button only hit-tests its label, so the Spacer would be a dead zone.
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!store.canSelectCandidate(row.candidate))
                        if !row.bankTexts.isEmpty {
                            Button {
                                inspectedCandidate = row
                            } label: {
                                Label("Transaction", systemImage: "info.circle")
                                    .labelStyle(.iconOnly)
                                    .foregroundStyle(Theme.accent)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Transaction")
                        }
                    }
                }
            } else {
                Text("No matching transaction yet. You can save the receipt without one.")
                    .foregroundStyle(Theme.textSecondary)
            }
            Button { store.selectCandidate(nil) } label: {
                HStack {
                    Text("Don’t link")
                    Spacer()
                    if store.selectedCandidate == nil && (store.hasLinkChoice || store.candidates.isEmpty) {
                        Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                    }
                }
            }
            .disabled(store.isBusy || !store.canMatchReceipts)
            if store.canPickTransaction {
                Button {
                    guard !showsReceiptGroup else { return }
                    showsTransactionPicker = true
                } label: {
                    Label("Find another transaction…", systemImage: "magnifyingglass")
                }
                .disabled(store.isBusy || showsReceiptGroup)
            }
        }
        if let suggestion = store.evidenceSuggestion {
            evidenceSection(suggestion)
        }
        Section {
            if store.hasUnknownSelectedReceiptKind {
                LabeledContent("Type") { Text("Unknown") }
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else if let error = store.confirmLineError {
                Text(error.title)
                Text(error.reviewMessage)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else if let adjustment = store.totalAdjustment {
                Text(adjustment.message(currency: store.detail?.summary.currency, locale: locale))
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Button("Save receipt") { Task { await store.confirmSelected() } }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(!store.canConfirmSelected)
                .frame(maxWidth: .infinity)
        }
    }

    private func evidenceSection(_ suggestion: ReceiptEvidenceSuggestion) -> some View {
        Section("Suggested receipt") {
            if let merchant = suggestion.target.rawShopName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !merchant.isEmpty, merchant != "[usunięto]" {
                Text(verbatim: merchant)
                LabeledContent("Date", value: suggestion.target.receiptDate)
            } else {
                Text("Receipt from \(suggestion.target.receiptDate)")
            }
            if let amount = suggestion.receiptAmount {
                LabeledContent("Total", value: [amount, suggestion.receiptCurrency].compactMap { $0 }.joined(separator: " "))
            }
            Button("Attach as evidence") { evidenceToConfirm = suggestion }
                .disabled(!store.canAttachEvidence)
        }
    }

    @ViewBuilder private var evidenceStatus: some View {
        switch store.evidenceState {
        case .idle:
            EmptyView()
        case .attaching:
            Section { ProgressView("Attaching evidence…") }
        case .attached:
            Section { EvidenceAttachedLabel() }
        case .failed(let error):
            Section {
                WarningLabel(text: Text(error.evidenceReviewMessage))
                Text(verbatim: error.reviewCode).font(.caption).foregroundStyle(Theme.textSecondary)
                if error.requiresEvidenceConflictRefresh || error == .notFound,
                   let receipt = store.receipts.first(where: { $0.receiptId == summary.receiptId }) {
                    Button("Try again") { Task { await store.select(receipt) } }
                        .disabled(store.isBusy)
                }
            }
        }
    }
}

private struct ReceiptGroupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let store: ReceiptReviewStore
    let receiptID: String
    @State private var hasCompletedLoad = false

    private var canReadGroup: Bool {
        store.detailID == receiptID && store.canOpenReceiptGroup
    }

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background)
                .navigationTitle("Group")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .privacySensitive()
        .task {
            guard !hasCompletedLoad else { return }
            if canReadGroup { await store.loadReceiptGroup() }
            guard !Task.isCancelled else { return }
            hasCompletedLoad = true
        }
    }

    @ViewBuilder private var content: some View {
        if canReadGroup, let group = store.receiptGroup {
            groupList(group)
        } else if canReadGroup, !hasCompletedLoad || store.isLoadingReceiptGroup {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Receipt group unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                if let message = store.receiptGroupFailure?.message { Text(message) }
            } actions: {
                if canReadGroup, store.receiptGroupFailure?.canRetry != false {
                    Button("Try again") { Task { await store.loadReceiptGroup() } }
                        .disabled(store.isGroupRetryDelayed)
                }
            }
        }
    }

    private func groupList(_ group: ReceiptDeviceGroupDetail) -> some View {
        List {
            Section("Receipts") {
                if let total = group.total {
                    LabeledContent("Total", value: total.amount.formatted(.currency(code: total.currency).locale(locale)))
                }
                ForEach(group.members) { member in
                    receiptRow(member)
                }
            }
            if let evidence = group.evidence {
                Section("Payment evidence") { receiptRow(evidence) }
            }
            if let transaction = group.linkedTransaction {
                Section("Bank transaction") {
                    Text(verbatim: transaction.accountLabel)
                    if let date = transaction.bookingDate {
                        LabeledContent("Date", value: date)
                    }
                    if let amount = transaction.amount {
                        LabeledContent("Booked amount", value: [amount, transaction.currency].compactMap { $0 }
                            .joined(separator: " "))
                    }
                }
            }
        }
    }

    private func receiptRow(_ receipt: ReceiptDeviceGroupMember) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                if let shop = receipt.shopName { Text(verbatim: shop) }
                else { Text("Unknown merchant") }
                if let date = receipt.date {
                    Text(verbatim: date).font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer()
            if let amount = receipt.amount {
                let displayAmount = receipt.currency.map { amount.formatted(.currency(code: $0).locale(locale)) }
                    ?? amount.formatted(.number.locale(locale))
                Text(verbatim: displayAmount)
                    .font(.subheadline.weight(.medium))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ReceiptTransactionPickerView: View {
    private struct SearchInput: Equatable {
        var query = ""
        var sort: ReceiptTransactionSort = .date
        var includeLinked = false
        var retryCount = 0
    }

    private struct SearchTaskID: Equatable {
        let input: SearchInput
        let hasV2Access: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let store: ReceiptReviewStore
    @State private var input = SearchInput()

    private func binding<Value: Equatable>(for keyPath: WritableKeyPath<SearchInput, Value>) -> Binding<Value> {
        Binding(get: { input[keyPath: keyPath] }, set: { value in
            guard value != input[keyPath: keyPath] else { return }
            store.cancelTransactionSearch()
            input[keyPath: keyPath] = value
        })
    }

    var body: some View {
        let usesV2 = store.canUseTransactionPickerV2
        NavigationStack {
            List {
                if store.canPickTransaction {
                    Section {
                        TextField("Search by amount or text", text: binding(for: \.query))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                        if usesV2 {
                            Picker("Sort", selection: binding(for: \.sort)) {
                                Text("Closest date").tag(ReceiptTransactionSort.date)
                                Text("Closest amount").tag(ReceiptTransactionSort.amount)
                            }
                            Toggle("Show linked", isOn: binding(for: \.includeLinked))
                                .tint(Theme.accent)
                        }
                    }
                    .disabled(store.isBusy)
                    if store.isBusy {
                        ProgressView("Linking transaction…")
                    }
                    if let error = store.transactionConfirmError {
                        confirmationError(error)
                    }
                    searchResults
                }
            }
            .navigationTitle("Bank transaction")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        store.cancelTransactionSearch()
                        dismiss()
                    }
                    .disabled(store.isBusy)
                }
            }
        }
        .privacySensitive()
        .interactiveDismissDisabled(store.isBusy)
        // A server rejection retries within the store without restarting this task.
        .task(id: SearchTaskID(input: input, hasV2Access: store.hasTransactionPickerV2Access)) { [input] in
            await store.searchTransactions(input.query, sort: input.sort, includeLinked: input.includeLinked)
        }
        .onDisappear { store.cancelTransactionSearch() }
    }

    @ViewBuilder private var searchResults: some View {
        switch store.transactionSearchState {
        case .idle:
            EmptyView()
        case .loading:
            ProgressView("Searching transactions…")
        case .results(let transactions):
            Section {
                if transactions.isEmpty {
                    ContentUnavailableView("No transactions", systemImage: "magnifyingglass")
                        .listRowBackground(Color.clear)
                }
                ForEach(transactions) { transaction in
                    if transaction.linkedTo != nil {
                        transactionRow(transaction)
                    } else {
                        Button {
                            Task { await store.confirmTransaction(transaction) }
                        } label: {
                            transactionRow(transaction)
                                // The whole row is the tap target, not just its text: a plain-style
                                // button only hit-tests its label, so the Spacer would be a dead zone.
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!store.canConfirmTransaction(transaction))
                    }
                }
                if let error = store.transactionPaginationError {
                    searchError(error)
                }
                if store.canLoadMoreTransactions {
                    if store.isLoadingMoreTransactions {
                        ProgressView("Searching transactions…")
                    } else {
                        let title: LocalizedStringKey = store.transactionPaginationError == nil ? "Load more" : "Try again"
                        Button(title) {
                            Task { await store.loadMoreTransactions() }
                        }
                        .disabled(store.isBusy)
                    }
                }
            } footer: {
                if transactions.contains(where: { $0.linkedTo == nil }) {
                    Text("Tap a transaction to link it and save the receipt.")
                }
            }
        case .failed(let error):
            Section {
                searchError(error)
                if !error.isAccessDenial || error == .forbidden {
                    Button("Try again") { input.retryCount += 1 }
                }
            }
        }
    }

    @ViewBuilder private func searchError(_ error: ReceiptError) -> some View {
        WarningLabel(text: Text("Couldn’t search transactions"))
        Text(error.reviewMessage).font(.caption).foregroundStyle(Theme.textSecondary)
    }

    private func transactionRow(_ transaction: BudgetReceiptTransactionSearchItemWire) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                Text(verbatim: amountText(transaction)).monospacedDigit()
            } label: {
                if let counterparty = transaction.counterparty ?? transaction.title {
                    Text(verbatim: counterparty)
                } else {
                    Text("Unknown")
                }
            }
            HStack {
                Text(verbatim: transaction.localizedPickerDate(locale: locale))
                if let delta = transaction.localizedPickerDateDelta(locale: locale) {
                    Text(delta).monospacedDigit()
                }
                Text(verbatim: transaction.accountLabel)
            }
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
            if let link = transaction.linkedTo {
                Label(linkLabel(for: link), systemImage: "link")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            if !store.transactionCurrencyMatches(transaction) {
                Text("Currency differs from the receipt")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func linkLabel(for link: ReceiptTransactionLink) -> LocalizedStringKey {
        switch link.kind {
        case .receipt: "Linked to a receipt"
        case .group: "Reserved for a receipt group"
        case .transfer: "Part of a transfer"
        case .unknown: "Linked transaction"
        }
    }

    private func amountText(_ transaction: BudgetReceiptTransactionSearchItemWire) -> String {
        guard let value = Decimal(string: transaction.amount, locale: Locale(identifier: "en_US_POSIX")) else {
            return "\(transaction.amount) \(transaction.currency)"
        }
        return value.formatted(.currency(code: transaction.currency).locale(locale))
    }

    private func confirmationError(_ error: ReceiptError) -> some View {
        Section {
            if error == .alreadyLinked || error == .versionConflict || error == .staleCandidate {
                Text(error.title)
            } else {
                Text("Couldn’t link the receipt")
            }
            if error == .alreadyLinked || error == .staleCandidate {
                Text(error.reviewMessage).font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Text(verbatim: error.reviewCode).font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }
}

extension BudgetReceiptTransactionSearchItemWire {
    /// Formats `YYYY-MM-DD` using the viewer's locale without shifting across time zones.
    func localizedPickerDate(locale: Locale) -> String {
        guard let date, let day = ReceiptDay(iso: date) else { return date ?? "—" }
        return day.date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale,
                             calendar: Calendar(identifier: .gregorian))
        )
    }

    func localizedPickerDateDelta(locale: Locale) -> LocalizedStringResource? {
        guard let dateDeltaDays else { return nil }
        let days = dateDeltaDays.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
        return LocalizedStringResource("\(days) d", locale: locale)
    }
}

private struct ReceiptHints: View {
    let gatewayStatus: ReceiptReviewSummary.GatewayStatusPayload?
    let payeeHost: String?
    let hasDocument: Bool?

    var body: some View {
        if let gatewayStatus, gatewayStatus != .unknown {
            LabeledContent("Payment", value: gatewayStatus.rawValue)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        if hasDocument == false, let payeeHost {
            Text("Payment without a document — download it from \(payeeHost)")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        } else if let payeeHost {
            Text(verbatim: payeeHost)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }
}

private struct ReceiptConfirmationOutcomeRow: View {
    let outcome: ReceiptConfirmationOutcome
    let showsFX: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let name = outcome.receipt.shopNameForDisplay { Text(verbatim: name) }
            else { Text("Receipt") }
            if let error = outcome.error {
                Text(error.reviewMessage).font(.caption).foregroundStyle(Theme.textSecondary)
            } else {
                Text("Receipt saved").font(.caption).foregroundStyle(Theme.textSecondary)
                if let linkOutcomeMessage = outcome.linkOutcomeMessage {
                    Text(linkOutcomeMessage).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                if showsFX, let fx = outcome.fxLink {
                    ReceiptFXBreakdown(fx: fx)
                }
                if let adjustment = outcome.adjustment {
                    Text(adjustment.message(currency: outcome.receipt.currency, locale: locale))
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            Text(verbatim: outcome.code).font(.caption2).foregroundStyle(Theme.textSecondary)
        }
    }
}

private struct ReceiptCandidateDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let row: ReceiptCandidateLabels.Row

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(verbatim: row.headline)
                    if let fx = row.candidate.fx {
                        ReceiptFXBreakdown(fx: fx)
                        if fx.conflicting {
                            Text("Conflicting conversion evidence")
                                .font(.caption.bold())
                                .foregroundStyle(Theme.textSecondary)
                        }
                    } else {
                        Text(verbatim: "\(row.candidate.displayAmount) \(row.candidate.currency)")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                if !row.bankTexts.isEmpty {
                    Section {
                        ForEach(row.bankTexts.lines, id: \.self) { line in
                            Text(verbatim: ReceiptCandidateLabels.bidiIsolated(line))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .privacySensitive()
    }
}

private struct ReceiptReviewErrorView: View {
    let error: ReceiptError
    var retry: (() -> Void)? = nil

    var body: some View {
        ContentUnavailableView {
            Label(error.title, systemImage: error.isAccessDenial ? "lock.fill" : "exclamationmark.triangle")
        } description: {
            Text(error.reviewMessage)
        } actions: {
            if let retry, !error.isAccessDenial {
                Button("Try again", action: retry)
            }
        }
    }
}
