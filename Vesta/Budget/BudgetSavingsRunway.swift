import Foundation

/// For how many months the savings would pay for the usual spending if no income came in. Every figure is hestia's.
struct BudgetSavingsRunway: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        /// Only these two have an estimate. A partial one can be wrong: a balance or a payment is missing or old.
        case available, partial
        case noBalance, noHistory, noSpending
    }

    let status: Status
    /// With one decimal and rounded down. Nil without an estimate.
    let months: Decimal?
    /// Nil while no balance is known, which isn't the same as no savings.
    let savings: Decimal?
    /// The day of the oldest balance in `savings`.
    let balanceDate: Date?
    /// The average of the complete months `from` to `to`.
    let monthlySpending: Decimal?
    let from: Date?
    let to: Date?

    func formattedMonths(locale: Locale) -> String? {
        months?.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }
}

extension BudgetSavingsRunway {
    /// Nil for a status that hestia added later, unless there is an estimate.
    init?(wire: BudgetAnalyticsMonthlyBudgetWire.SavingsRunway) throws {
        // Every amount is read first: a bad one is an error, also where there is no card.
        months = try wire.months.map(BudgetWire.decimal)
        savings = try wire.savings.map(BudgetWire.decimal)
        monthlySpending = try wire.monthlySpending.map(BudgetWire.decimal)
        balanceDate = wire.balanceDate.flatMap(BudgetWire.day)
        from = wire.from.flatMap { BudgetWire.day("\($0)-01") }
        to = wire.to.flatMap { BudgetWire.day("\($0)-01") }
        switch wire.status {
        case "available": status = .available
        case "no_balance": status = .noBalance
        case "no_history": status = .noHistory
        case "no_spending": status = .noSpending
        default:
            guard wire.status == "partial" || months != nil else { return nil }
            status = .partial
        }
    }
}

extension BudgetAnalyticsMonthlyBudgetWire {
    struct SavingsRunway: Codable, Hashable, Sendable {
        let status: String
        let savings: String?
        let balanceDate: String?
        let monthlySpending: String?
        let months: String?
        /// Months such as "2026-10".
        let from: String?
        let to: String?

        private enum CodingKeys: String, CodingKey {
            case status, savings, balanceDate = "balance_date", monthlySpending = "monthly_spending", months, from, to
        }
    }
}
