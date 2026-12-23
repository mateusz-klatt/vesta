import SwiftUI

/// What will be left at the month end at the present pace, and how hestia gets there from what remains now.
struct BudgetForecastCard: View {
    @Environment(\.locale) private var locale
    /// Nil while there is too little history for one.
    let forecast: BudgetForecast?
    let remainingNow: Decimal?
    let currency: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Forecast for the month end").font(.headline).accessibilityAddTraits(.isHeader)
            if let forecast {
                result(forecast)
                steps(forecast)
            } else {
                Text("Too little history for a forecast").foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.subheadline)
        .labeledContentStyle(BudgetRowStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("budget.forecast")
    }

    private func result(_ forecast: BudgetForecast) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: format(forecast.remaining))
                .font(.title.weight(.semibold))
                .foregroundStyle(forecast.remaining < 0 ? Color.red : Theme.textPrimary)
            // In words too, so that it doesn't depend on the colour.
            if let status = forecast.status.title {
                Text(status).foregroundStyle(forecast.status == .withinBudget ? Theme.textSecondary : Color.red)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func steps(_ forecast: BudgetForecast) -> some View {
        if let day = forecast.exhaustionDay {
            LabeledContent("Budget runs out on day", value: String(day))
        }
        Divider()
        if let remainingNow { line("Remaining now", remainingNow) }
        // A step of nothing explains nothing.
        if !forecast.expectedIncome.isZero { line("Expected income", forecast.expectedIncome) }
        if !forecast.unsettled.isZero { line("Not booked yet", -forecast.unsettled) }
        if !forecast.fixedPayments.isZero { line("Fixed payments still due", -forecast.fixedPayments) }
        if !forecast.everydaySpending.isZero { line("Everyday spending at this pace", -forecast.everydaySpending) }
    }

    private func line(_ title: LocalizedStringResource, _ amount: Decimal) -> some View {
        LabeledContent { Text(verbatim: format(amount)) } label: { Text(title) }
    }

    private func format(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: currency).locale(locale))
    }
}

/// How much can be moved to savings now, in total and from whose accounts.
struct BudgetSavingsCard: View {
    @Environment(\.locale) private var locale
    let savings: BudgetForecast.Savings
    let currency: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isMissing ? "Missing on the accounts" : "You can move to savings")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let spare = savings.spare {
                Text(verbatim: format(spare.magnitude))
                    .font(.title.weight(.semibold))
                    .foregroundStyle(isMissing ? Color.red : Theme.textPrimary)
                if savings.isOutOfDate { warning("Out of date") }
            } else {
                warning("Incomplete")
            }
            if savings.showsShares {
                ForEach(savings.shares) { share in
                    LabeledContent {
                        if let spare = share.spare {
                            Text(verbatim: format(spare)).foregroundStyle(spare < 0 ? Color.red : Theme.textPrimary)
                        } else {
                            warning("Incomplete")
                        }
                    } label: {
                        BudgetHolderName(holder: share.holder)
                    }
                }
            }
        }
        .font(.subheadline)
        .labeledContentStyle(BudgetRowStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("budget.savings")
    }

    private var isMissing: Bool { savings.spare.map { $0 < 0 } == true }

    private func warning(_ text: LocalizedStringResource) -> some View {
        Text(text).font(.caption).foregroundStyle(Theme.accentText)
    }

    private func format(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: currency).locale(locale))
    }
}

/// Whose account it is: joint, a person's name, or nobody's yet.
struct BudgetHolderName: View {
    let holder: BudgetMoney.Holder?

    var body: some View {
        switch holder {
        case .joint: Text("Joint")
        case .person(let name) where !name.isEmpty: Text(verbatim: name)
        case .other(let name): Text(verbatim: name)
        case .person, nil: Text("Not set")
        }
    }
}

/// The amount next to its label, or below it when the text is very large.
private struct BudgetRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        @Environment(\.dynamicTypeSize) private var textSize
        let configuration: Configuration

        var body: some View {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    configuration.label
                    configuration.content.foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            } else {
                LabeledContent(configuration)
            }
        }
    }
}

private extension BudgetForecast.Status {
    var title: LocalizedStringResource? {
        switch self {
        case .withinBudget: "Within budget"
        case .runsOut: "Over budget pace"
        case .alreadyReached: "Budget reached"
        case .other: nil
        }
    }
}
