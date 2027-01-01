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
                Text(status).foregroundStyle(forecast.status.isWarning ? Color.red : Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func steps(_ forecast: BudgetForecast) -> some View {
        if let day = forecast.exhaustionDay {
            LabeledContent("Budget runs out on day", value: day.formatted(.number.locale(locale)))
        }
        Divider()
        if let remainingNow { line("Remaining now", remainingNow) }
        ForEach(forecast.steps, id: \.kind) { line($0.kind.title, $0.amount) }
    }

    private func line(_ title: LocalizedStringResource, _ amount: Decimal) -> some View {
        LabeledContent { Text(verbatim: format(amount)) } label: { Text(title) }
    }

    private func format(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: currency).locale(locale))
    }
}

extension BudgetForecast.Savings.Advice {
    var isAlarming: Bool {
        if case .shortfall(_, _, let isMinor) = self { !isMinor } else { false }
    }

    @MainActor func message(currency: String, locale: Locale) -> LocalizedStringResource {
        switch self {
        case .shortfall(let amount, let date, _):
            // With every decimal, so that missing money never reads as zero.
            let money = ReceiptTotalAdjustment.money("\(amount)", currency, locale, decimals: -amount.exponent)
            return "On \(BudgetStore.dayTitle(for: date, locale: locale)) you may be \(money) short even if you stay within budget."
        case .noTransfer:
            return "No transfer needed if you stay within budget and income arrives on time."
        }
    }
}

/// What the current accounts hold now, and how far that goes until the month ends.
struct BudgetSavingsCard: View {
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var textSize
    let savings: BudgetForecast.Savings
    let currency: String
    /// The last day of the month.
    let monthEnd: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Available on accounts now").font(.headline).accessibilityAddTraits(.isHeader)
            leftNow
            if savings.isIncomplete { incomplete }
            if let stillToPay = savings.stillToPay {
                Divider()
                line("Expected spending", stillToPay)
            }
            if let forecast = savings.forecast {
                line(
                    "Forecast for \(day(monthEnd)) without further income", forecast,
                    note: savings.canBeSaved ? "You can move to savings" : nil
                )
            }
            advice
            DisclosureGroup {
                details
            } label: {
                Text("How it adds up")
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 36) // 44 to tap, with the group's own padding.
                    .accessibilityIdentifier("budget.savings.details")
            }
        }
        .font(.subheadline)
        .labeledContentStyle(BudgetRowStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("budget.savings")
    }

    @ViewBuilder private var leftNow: some View {
        if let leftNow = savings.leftNow {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: format(leftNow))
                    .font(.title.weight(.semibold))
                    .foregroundStyle(leftNow < 0 ? Color.red : Theme.textPrimary)
                Text("Left, not counting next month's income").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            Text("Unknown: an account balance, card limit, or up-to-date transaction list is missing")
                .foregroundStyle(Theme.textSecondary)
        }
    }

    @ViewBuilder private var advice: some View {
        if let advice = savings.advice {
            Text(advice.message(currency: currency, locale: locale))
                .foregroundStyle(advice.isAlarming ? Color.red : Theme.textSecondary)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What is left is the current accounts minus card debt and income that already came in for the next month. It includes money from earlier months. Spending until the month ends still has to come out of it.")
                .foregroundStyle(Theme.textSecondary)
            if let outlook = savings.outlook {
                line("Lowest projected balance with expected income · \(day(outlook.lowestOn))", outlook.lowest)
                if let income = outlook.expectedIncome { line("Expected income", income) }
                if let rent = outlook.rentCover { line("Covered by rent", rent) }
                if let spending = outlook.everydaySpending { line("Everyday spending within budget", spending) }
            }
            if savings.showsShares { ForEach(savings.shares) { line($0) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(
        _ title: LocalizedStringResource, _ amount: Decimal, note: LocalizedStringResource? = nil
    ) -> some View {
        LabeledContent {
            Text(verbatim: format(amount)).foregroundStyle(Theme.textPrimary)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let note { Text(note).font(.caption).foregroundStyle(Theme.textSecondary) }
            }
        }
    }

    private func line(_ share: BudgetForecast.Savings.Share) -> some View {
        LabeledContent {
            VStack(alignment: textSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                if let spare = share.spare {
                    Text(verbatim: format(spare)).foregroundStyle(Theme.textPrimary)
                } else {
                    incomplete
                }
                if let leftNow = share.leftNow, let stillToPay = share.stillToPay {
                    // Isolates keep the two amounts from left to right in Arabic, Persian and Hebrew too.
                    Text(verbatim: "\u{2066}\u{2068}\(format(leftNow))\u{2069} − \u{2068}\(format(stillToPay))\u{2069}\u{2069}")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        } label: {
            BudgetHolderName(holder: share.holder)
        }
    }

    private var incomplete: some View {
        Text("Incomplete").font(.caption).foregroundStyle(Theme.accentText)
    }

    private func day(_ date: Date) -> String { BudgetStore.dayTitle(for: date, locale: locale) }

    private func format(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: currency).locale(locale))
    }
}

/// How many months of spending the savings cover, or why nobody can say. It is no alarm, so nothing is red.
struct BudgetRunwayCard: View {
    @Environment(\.locale) private var locale
    let runway: BudgetSavingsRunway
    let currency: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Savings cover this many months of spending").font(.headline).accessibilityAddTraits(.isHeader)
            if let reason = runway.status.reason { Text(reason).foregroundStyle(Theme.textSecondary) }
            if let months = runway.formattedMonths(locale: locale) {
                Text(verbatim: months).font(.title.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            }
            if runway.status == .partial {
                Text("Incomplete").font(.caption).foregroundStyle(Theme.accentText)
            }
            if let savings = runway.savings {
                Divider()
                line(Text(verbatim: savingsTitle), savings)
            }
            if let spending = runway.monthlySpending, let from = runway.from, let to = runway.to {
                line(Text("Average monthly spending (\(month(from)) – \(month(to)))"), spending)
            }
            if runway.months != nil {
                Text("No income is counted, so no salary, rent or benefit. Loan instalments count in full.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.subheadline)
        .labeledContentStyle(BudgetRowStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("budget.runway")
    }

    /// With the day of the balance, as in "Savings · 1 Jan".
    private var savingsTitle: String {
        [
            String(localized: LocalizedStringResource("Savings", locale: locale)),
            runway.balanceDate.map { BudgetStore.dayTitle(for: $0, locale: locale) },
        ].compactMap { $0 }.joined(separator: " · ")
    }

    private func line(_ title: Text, _ amount: Decimal) -> some View {
        LabeledContent {
            Text(verbatim: amount.formatted(.currency(code: currency).locale(locale))).foregroundStyle(Theme.textPrimary)
        } label: {
            title
        }
    }

    private func month(_ date: Date) -> String { BudgetStore.shortMonthTitle(for: date, locale: locale) }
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
            Group {
                if textSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        configuration.label
                        configuration.content.foregroundStyle(Theme.textSecondary)
                    }
                } else {
                    LabeledContent(configuration)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private extension BudgetForecast.Status {
    var title: LocalizedStringResource? {
        switch self {
        case .withinBudget: "Within budget"
        case .runsOut: "Over budget pace"
        case .alreadyReached: "Budget reached"
        case .noBudget: "No budget"
        case .other: nil
        }
    }

    var isWarning: Bool { self == .runsOut || self == .alreadyReached }
}

private extension BudgetSavingsRunway.Status {
    /// Why there is no estimate.
    var reason: LocalizedStringResource? {
        switch self {
        case .available, .partial: nil
        case .noBalance: "No balance from the bank"
        case .noHistory: "Not enough history: three complete months are needed."
        case .noSpending: "No spending was recorded in these months."
        }
    }
}

private extension BudgetForecast.Step.Kind {
    var title: LocalizedStringResource {
        switch self {
        case .expectedIncome: "Expected income"
        case .unsettled: "Not booked yet"
        case .fixedPayments: "Fixed payments still due"
        case .everydaySpending: "Everyday spending at this pace"
        }
    }
}
