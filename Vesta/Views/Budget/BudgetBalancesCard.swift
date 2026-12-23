import SwiftUI

/// Where the money is now: current accounts, card debt, savings and the rest, each by person.
struct BudgetBalancesCard: View {
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var textSize
    let balances: BudgetStore.Balances

    var body: some View {
        switch balances {
        case .hidden:
            EmptyView()
        case .failed:
            card { Text("Account balances could not be loaded.").foregroundStyle(Theme.textSecondary) }
        case .loaded(let money):
            card { ForEach(money.sections) { section($0) } }
        }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Where the money is").font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("budget.balances")
    }

    private func section(_ section: BudgetMoney.Section) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            row(Text(section.kind.title), totals: section.totals, isIncomplete: section.isIncomplete)
                .font(.subheadline.weight(.semibold))
            ForEach(section.groups) { group in
                if section.showsHolders {
                    row(holderName(group.holder), totals: section.showsSubtotal(of: group) ? group.totals : [])
                        .font(.subheadline.weight(.medium))
                }
                ForEach(group.accounts) { account($0) }
            }
        }
    }

    /// Side by side, or one below the other when the text is very large.
    private func line(spacing: CGFloat, @ViewBuilder _ content: () -> some View) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: spacing))
        return layout { content() }
    }

    private func row(_ title: Text, totals: [BudgetMoney.Amount], isIncomplete: Bool = false) -> some View {
        line(spacing: 12) {
            line(spacing: 8) {
                title.fixedSize(horizontal: false, vertical: true)
                if isIncomplete { warning("Incomplete") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: textSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                ForEach(totals, id: \.currency) { Text(verbatim: format($0)) }
            }
            .layoutPriority(1)
        }
        .foregroundStyle(Theme.textPrimary)
        .accessibilityElement(children: .combine)
    }

    private func account(_ account: BudgetMoney.Account) -> some View {
        line(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: account.title).fixedSize(horizontal: false, vertical: true)
                line(spacing: 6) {
                    if let fetchedAt = account.fetchedAt {
                        Text(verbatim: fetchedAt.formatted(
                            .dateTime.day().month(.abbreviated).hour().minute().locale(locale)
                        ))
                    }
                    if account.isStale { warning("Out of date") }
                }
                .font(.caption)
                if let held = account.held {
                    Text("\(format(held)) blocked").font(.caption)
                }
                // Not in place of the amount: a sentence there would leave no room for the name.
                if account.amount == nil {
                    warning(account.lacksLimit ? "Card limit not set" : "No balance from the bank")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let amount = account.amount {
                Text(verbatim: format(amount)).layoutPriority(1)
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.textSecondary)
        .accessibilityElement(children: .combine)
    }

    private func warning(_ text: LocalizedStringResource) -> some View {
        Text(text).font(.caption).foregroundStyle(Theme.accentText)
    }

    private func holderName(_ holder: BudgetMoney.Holder?) -> Text {
        switch holder {
        case .joint: Text("Joint")
        case .person(let name) where !name.isEmpty: Text(verbatim: name)
        case .other(let name): Text(verbatim: name)
        case .person, nil: Text("Not set")
        }
    }

    private func format(_ amount: BudgetMoney.Amount) -> String {
        amount.value.formatted(.currency(code: amount.currency).locale(locale))
    }
}

private extension BudgetMoney.Kind {
    var title: LocalizedStringResource {
        switch self {
        case .current: "Current accounts"
        case .creditCard: "Card debt"
        case .savings: "Savings"
        case .other: "Other accounts"
        }
    }
}
