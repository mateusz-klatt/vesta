import SwiftUI

struct BudgetView: View {
    @Environment(\.dismiss) private var dismiss
    let store: BudgetStore
    var onClose: () -> Void = {}
    @State private var shownCategory: BudgetCategory?

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background)
                .navigationTitle("Budget")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            onClose()
                            store.clear()
                            dismiss()
                        }
                    }
                    if store.isRefreshing {
                        ToolbarItem(placement: .primaryAction) { ProgressView() }
                    }
                }
                .task {
                    if !closeIfDenied() {
                        await store.load()
                    }
                }
                .onChange(of: store.isDenied) { _, denied in
                    if denied { closeIfDenied() }
                }
                .onChange(of: store.isCleared) { _, cleared in
                    if cleared {
                        shownCategory = nil
                        onClose()
                        dismiss()
                    }
                }
                .navigationDestination(item: $shownCategory) { category in
                    BudgetCategoryTransactionsView(store: store, category: category)
                }
        }
        .privacySensitive()
        .onDisappear {
            onClose()
            store.clear()
        }
    }

    @discardableResult
    func closeIfDenied() -> Bool {
        guard store.isDenied else { return false }
        shownCategory = nil
        onClose()
        dismiss()
        return true
    }

    @ViewBuilder private var content: some View {
        switch store.state {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            if let overview = store.overview {
                loaded(overview)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .unavailable:
            errorView(store.failure ?? .unavailable)
        case .unauthorized:
            errorView(store.failure ?? .unauthorized)
        case .forbidden:
            errorView(.forbidden)
        case .failed:
            errorView(store.failure ?? .failed)
        }
    }

    private func loaded(_ overview: BudgetMonthly) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                BudgetMonthSwitcher(store: store)
                if store.isDelegatedReadOnly {
                    Text("Viewing a shared budget (read-only)")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityIdentifier("budget.sharedReadOnly")
                }
                BudgetSummaryCard(overview: overview, dataAsOf: store.dataAsOf)
                BudgetBalancesCard(balances: store.balances)
                forecast(overview)
                if let runway = overview.savingsRunway {
                    BudgetRunwayCard(runway: runway, currency: overview.currency)
                }
                categories(overview)
                if store.overviewState != .idle || store.chartsState != .idle {
                    BudgetNativeOverviewCard(
                        overviewState: store.overviewState,
                        chartsState: store.chartsState,
                        currency: overview.currency,
                        onRetryOverview: { Task { await store.retryOverview() } },
                        onRetryCharts: { Task { await store.retryCharts() } }
                    )
                }
                if store.categoriesState != .idle || store.overviewState != .idle {
                    BudgetNativeCategoriesCard(
                        overviewState: store.overviewState,
                        categoriesState: store.categoriesState,
                        onRetryOverview: { Task { await store.retryOverview() } },
                        onRetryCategories: { Task { await store.retryCategories() } }
                    )
                }
                BudgetTransactionsCard(store: store)
            }
            .padding()
        }
        .refreshable { await store.refresh() }
    }

    @ViewBuilder private func forecast(_ overview: BudgetMonthly) -> some View {
        switch overview.forecast {
        case .notOffered:
            if let pace = overview.pace {
                BudgetPaceCard(pace: pace, currency: overview.currency)
            }
        case .none:
            EmptyView()
        case .tooLittleHistory:
            BudgetForecastCard(forecast: nil, remainingNow: nil, currency: overview.currency)
        case .available(let forecast):
            BudgetForecastCard(
                forecast: forecast, remainingNow: overview.summary?.remaining, currency: overview.currency
            )
            if let savings = forecast.savings {
                BudgetSavingsCard(savings: savings, currency: overview.currency, monthEnd: store.monthEnd)
            }
        }
    }

    private func categories(_ overview: BudgetMonthly) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Categories").font(.headline)
                Spacer()
                if store.categoryID != nil {
                    Button("Clear category filter") {
                        Task { await store.selectCategory(nil) }
                    }
                    .font(.caption)
                }
            }
            if overview.categories.isEmpty {
                Text("No categories").foregroundStyle(Theme.textSecondary)
            }
            ForEach(overview.categoriesBySpending) { category in
                if category.isOneOff {
                    BudgetCategoryRow(
                        category: category, currency: overview.currency,
                        colorHue: BudgetCategoryHue.hue(for: category, catalog: store.categoryCatalog)
                    )
                } else {
                    Button {
                        shownCategory = category
                        Task { await store.selectCategory(category.id) }
                    } label: {
                        BudgetCategoryRow(
                            category: category, currency: overview.currency,
                            colorHue: BudgetCategoryHue.hue(for: category, catalog: store.categoryCatalog)
                        )
                        // The whole row is the tap target, not just its text: a plain-style
                        // button only hit-tests its label, so the Spacer would be a dead zone.
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("budget.categoryRow")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }

    private func errorView(_ error: BudgetError) -> some View {
        BudgetErrorView(error: error) { Task { await store.load() } }
    }
}

private struct BudgetErrorView: View {
    let error: BudgetError
    let retry: () -> Void

    private var isDenied: Bool { error.isAccessDenial }

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(error.title)
            } icon: {
                Image(systemName: isDenied ? "lock.fill" : "exclamationmark.triangle")
            }
        } description: {
            Text(error.message)
        } actions: {
            if !isDenied {
                Button("Try again", action: retry)
            }
        }
    }
}

private struct BudgetMonthSwitcher: View {
    @Environment(\.locale) private var locale
    let store: BudgetStore

    var body: some View {
        HStack {
            Button { Task { await store.previousMonth() } } label: {
                Image(systemName: "chevron.left")
            }
            .tint(Theme.accent)
            .accessibilityLabel("Previous month")
            Text(verbatim: BudgetStore.monthTitle(for: store.monthDate, locale: locale))
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity)
            Button { Task { await store.nextMonth() } } label: {
                Image(systemName: "chevron.right")
            }
            .tint(Theme.accent)
            .accessibilityLabel("Next month")
            .disabled(!store.canGoNext)
            if store.availableCurrencies.count > 1 {
                Menu {
                    ForEach(store.availableCurrencies, id: \.self) { code in
                        Button {
                            Task { await store.selectCurrency(code) }
                        } label: {
                            if code == store.currency {
                                Label(code, systemImage: "checkmark")
                            } else {
                                Text(verbatim: code)
                            }
                        }
                    }
                } label: {
                    Text(verbatim: store.currency ?? "—")
                        .font(.subheadline.weight(.medium))
                }
                .accessibilityLabel("Currency")
            }
        }
    }
}

private struct BudgetSummaryCard: View {
    @Environment(\.locale) private var locale
    let overview: BudgetMonthly
    let dataAsOf: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let summary = overview.summary {
                VStack(alignment: .leading, spacing: 4) {
                    Text(overview.isCurrentMonth ? "Remaining now" : "Remaining").font(.headline)
                    Text(verbatim: format(summary.remaining))
                        .font(.largeTitle.weight(.semibold))
                        .foregroundStyle(summary.remaining < 0 ? Color.red : Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                .accessibilityElement(children: .combine)
                HStack(alignment: .top, spacing: 12) {
                    metric("Spent", amount: summary.spent)
                    metric("Budget", amount: summary.startBudget)
                }
            } else {
                Text("No budget configured for this month.")
                    .foregroundStyle(Theme.textSecondary)
            }
            if let dataAsOf {
                LabeledContent {
                    Text(dataAsOf.formatted(
                        .dateTime.day().month(.abbreviated).year().hour().minute().locale(locale)
                    ))
                } label: {
                    Text("Data as of")
                }
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }

    private func metric(_ title: LocalizedStringResource, amount: Decimal) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(Theme.textSecondary)
            Text(verbatim: format(amount)).font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func format(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: overview.currency).locale(locale))
    }
}

private struct BudgetPaceCard: View {
    @Environment(\.locale) private var locale
    let pace: BudgetPace
    let currency: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                Text(status)
            } label: {
                Text("Pace")
            }
            if let projected = pace.projectedMonthSpend {
                LabeledContent("Projected month spend") {
                    Text(verbatim: projected.formatted(.currency(code: currency).locale(locale)))
                }
            }
            if let day = pace.exhaustionDay {
                LabeledContent("Budget runs out on day", value: String(day))
            }
        }
        .font(.subheadline)
        .vestaCard()
    }

    private var status: LocalizedStringResource {
        switch pace.status {
        case .historical: "Previous month"
        case .noBudget: "No budget"
        case .alreadyReached: "Budget reached"
        case .noPositivePace: "No spending pace"
        case .runsOut: "Over budget pace"
        case .withinBudget: "Within budget"
        }
    }
}

private struct BudgetCategoryRow: View {
    @Environment(\.locale) private var locale
    let category: BudgetCategory
    let currency: String
    let colorHue: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let colorHue { BudgetCategoryDot(hue: colorHue) }
                Group {
                    if let name = category.name { Text(verbatim: name) }
                    else { Text("Uncategorised") }
                }
                .foregroundStyle(Theme.textPrimary)
                Spacer()
                if !category.isOneOff {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            HStack {
                Text(verbatim: category.displayedSpending.formatted(.currency(code: currency).locale(locale)))
                if let limit = category.limit {
                    Text(verbatim: "/ \(limit.monthlyLimit.formatted(.currency(code: currency).locale(locale)))")
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text(verbatim: "\(percent(limit))%")
                        .foregroundStyle(limit.isOver ? Color.red : Theme.textSecondary)
                } else {
                    Spacer()
                    Text("No limit").foregroundStyle(Theme.textSecondary)
                }
            }
            .font(.subheadline)
            if let limit = category.limit {
                ProgressView(value: progress(limit), total: 100)
                    .tint(limit.isOver ? .red : Theme.accent)
                    .accessibilityLabel("Budget used")
            }
        }
    }

    private func percent(_ limit: BudgetCategoryLimit) -> Int {
        NSDecimalNumber(decimal: limit.percentUsedFloor).intValue
    }

    private func progress(_ limit: BudgetCategoryLimit) -> Double {
        min(100, max(0, NSDecimalNumber(decimal: limit.percentUsedFloor).doubleValue))
    }
}

private struct BudgetNativeOverviewCard: View {
    @Environment(\.locale) private var locale
    let overviewState: BudgetStore.SectionState<BudgetOverview>
    let chartsState: BudgetStore.SectionState<BudgetChartSeries?>
    let currency: String
    let onRetryOverview: () -> Void
    let onRetryCharts: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Total").font(.headline)
                Spacer()
                if case .loaded(let overview) = overviewState {
                    Text(verbatim: overview.period)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            switch overviewState {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView().frame(maxWidth: .infinity)
            case .failed(let error):
                BudgetCardFailure(error: error, onRetry: onRetryOverview)
            case .loaded(let overview):
                ForEach(overview.currencies, id: \.currency) { total in
                    HStack {
                        Text(verbatim: total.currency)
                        Spacer()
                        Text("Spent").foregroundStyle(Theme.textSecondary)
                        Text(verbatim: total.netSpending.formatted(.currency(code: total.currency).locale(locale)))
                    }
                    .font(.subheadline)
                }
            }
            switch chartsState {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView().frame(maxWidth: .infinity)
            case .failed(let error):
                BudgetCardFailure(error: error, onRetry: onRetryCharts)
            case .loaded(let charts):
                if let charts, !charts.months.isEmpty {
                    Text("Spent").font(.caption).foregroundStyle(Theme.textSecondary)
                    BudgetMonthlyBars(months: charts.months, currency: currency)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }
}

private struct BudgetCardFailure: View {
    let error: BudgetError
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(error.message)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            Button("Try again", action: onRetry)
                .font(.subheadline)
        }
    }
}

private struct BudgetMonthlyBars: View {
    @Environment(\.locale) private var locale
    let months: [BudgetChartMonth]
    let currency: String

    private var maximum: Double {
        max(1, months.map(value).max() ?? 1)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(months) { month in
                VStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: max(3, 64 * value(month) / maximum))
                    Text(verbatim: String(month.period.suffix(2)))
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(month.period) \(amount(month))"))
            }
        }
        .frame(height: 84, alignment: .bottom)
    }

    private func value(_ month: BudgetChartMonth) -> Double {
        let number = NSDecimalNumber(decimal: month.spent).doubleValue
        return number.isFinite ? max(0, number) : 0
    }

    private func amount(_ month: BudgetChartMonth) -> String {
        month.spent.formatted(.currency(code: currency).locale(locale))
    }
}

/// The decorative colour dot beside a category name; VoiceOver reads only the name next to it.
private struct BudgetCategoryDot: View {
    let hue: Int

    var body: some View {
        Circle()
            .fill(Color(
                hue: BudgetCategoryHue.fraction(hue),
                saturation: BudgetCategoryHue.saturation,
                brightness: BudgetCategoryHue.brightness
            ))
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

private struct BudgetNativeCategoriesCard: View {
    @Environment(\.locale) private var locale
    let overviewState: BudgetStore.SectionState<BudgetOverview>
    let categoriesState: BudgetStore.SectionState<[BudgetCategoryDefinition]>
    let onRetryOverview: () -> Void
    let onRetryCategories: () -> Void

    private var overview: BudgetOverview? {
        if case .loaded(let value) = overviewState { return value }
        return nil
    }

    private var definitions: [BudgetCategoryDefinition] {
        if case .loaded(let value) = categoriesState { return value }
        return []
    }

    private struct Row: Identifiable {
        let id: String
        let title: String?
        let total: BudgetOverviewCategory?
        let colorHue: Int?
        let archived: Bool
    }

    private var rows: [Row] {
        let byID = Dictionary(definitions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = (overview?.categories ?? []).sorted { $0.netSpending > $1.netSpending }.map { total in
            let definition = total.categoryID.flatMap { byID[$0] }
            return Row(
                id: total.id, title: total.name ?? definition?.title, total: total,
                colorHue: definition?.colorHue, archived: definition?.archived ?? total.archived
            )
        }
        let represented = Set((overview?.categories ?? []).compactMap(\.categoryID))
        result.append(contentsOf: definitions.filter { !represented.contains($0.id) }.map {
            Row(id: $0.id, title: $0.title, total: nil, colorHue: $0.colorHue, archived: $0.archived)
        })
        var ids = Set<String>()
        return result.filter { ids.insert($0.id).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Categories").font(.headline)
            if case .loading = categoriesState {
                ProgressView().frame(maxWidth: .infinity)
            } else if case .failed(let error) = categoriesState {
                BudgetCardFailure(error: error, onRetry: onRetryCategories)
            } else if case .failed(let error) = overviewState, rows.isEmpty {
                BudgetCardFailure(error: error, onRetry: onRetryOverview)
            } else if rows.isEmpty {
                Text("No categories").foregroundStyle(Theme.textSecondary)
            }
            ForEach(rows) { row in
                HStack {
                    if let hue = BudgetCategoryHue.valid(row.colorHue) { BudgetCategoryDot(hue: hue) }
                    Group {
                        if let title = row.title { Text(verbatim: title) }
                        else { Text("Uncategorised") }
                    }
                    .strikethrough(row.archived)
                    Spacer()
                    if let total = row.total {
                        Text(verbatim: total.netSpending.formatted(.currency(code: total.currency).locale(locale)))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .font(.subheadline)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }
}

private struct BudgetTransactionsCard: View {
    let store: BudgetStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Transactions").font(.headline)
                Spacer()
                Text(verbatim: "\(store.filteredTotal)")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            BudgetTransactionRows(store: store)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }
}

private struct BudgetCategoryTransactionsView: View {
    let store: BudgetStore
    let category: BudgetCategory

    var body: some View {
        Group {
            switch store.state {
            case .unauthorized:
                BudgetErrorView(error: store.failure ?? .unauthorized) { Task { await store.load() } }
            case .forbidden:
                BudgetErrorView(error: .forbidden) { Task { await store.load() } }
            case .unavailable:
                BudgetErrorView(error: store.failure ?? .unavailable) { Task { await store.load() } }
            case .failed:
                BudgetErrorView(error: store.failure ?? .failed) { Task { await store.load() } }
            case .loading, .loaded:
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if store.isLoading && store.transactions.isEmpty {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            BudgetTransactionRows(store: store)
                        }
                    }
                    .padding()
                }
                .accessibilityIdentifier("budget.categoryDetail")
            }
        }
        .background(Theme.background)
        .navigationTitle(category.name.map { Text(verbatim: $0) } ?? Text("Uncategorised"))
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
    }
}

private struct BudgetTransactionRows: View {
    let store: BudgetStore

    var body: some View {
        if store.transactions.isEmpty && !store.isLoading {
            Text("No transactions").foregroundStyle(Theme.textSecondary)
        }
        ForEach(store.transactions) { transaction in
            BudgetTransactionRow(transaction: transaction)
            if transaction.id != store.transactions.last?.id { Divider() }
        }
        if store.nextCursor != nil {
            Button { Task { await store.loadMore() } } label: {
                if store.isLoadingMore { ProgressView() }
                else { Text("Load more") }
            }
            .disabled(store.isLoading || store.isLoadingMore)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct BudgetTransactionRow: View {
    @Environment(\.locale) private var locale
    let transaction: BudgetTransaction

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let title = transaction.payee ?? transaction.details {
                    Text(verbatim: title)
                } else {
                    Text("Transaction")
                }
                if transaction.payee != nil, let details = transaction.details {
                    Text(verbatim: details).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                if let date = transaction.bookingDate {
                    Text(verbatim: date).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                if let chip = BudgetTransactionReceiptChip(receipt: transaction.receipt, locale: locale) {
                    chip
                }
            }
            Spacer()
            Text(verbatim: transaction.formattedAmount(locale: locale))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(transaction.isCredit ? Color.green : Theme.textPrimary)
        }
    }
}

struct BudgetTransactionReceiptChip: View {
    private let details: String
    private let locale: Locale
    let needsReview: Bool

    init?(receipt: BudgetTransactionReceipt?, locale: Locale) {
        guard let receipt else { return nil }
        self.locale = locale
        needsReview = receipt.status == .needsReview
        let amount: String? = if let total = receipt.total, let currency = receipt.currency {
            total.formatted(.currency(code: currency).locale(locale))
        } else {
            nil
        }
        details = [receipt.shopName, amount].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var text: String { details.isEmpty ? "🧾" : "🧾 \(details)" }

    var body: some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((needsReview ? Color.orange : Theme.textSecondary).opacity(0.12), in: Capsule())
            .accessibilityLabel(Text("Receipt"))
            .accessibilityValue(Text(verbatim: accessibilityDetails))
    }

    private var accessibilityDetails: String {
        guard needsReview else { return details }
        let status = String(localized: "Needs review", locale: locale)
        return details.isEmpty ? status : "\(details) · \(status)"
    }
}
