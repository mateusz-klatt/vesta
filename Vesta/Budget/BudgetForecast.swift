import Foundation

/// The rest of the month at the present pace, and what can be moved to savings now.
/// Every figure is hestia's, so the web and both apps show the same ones.
struct BudgetForecast: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case withinBudget, runsOut, alreadyReached, noBudget
        /// Something hestia added later. The figures still say it all.
        case other
    }

    let status: Status
    /// Still expected this month. hestia counts it in the forecast, and "remaining now" doesn't have it yet.
    let expectedIncome: Decimal
    /// Paid already, but not booked by the bank yet.
    let unsettled: Decimal
    let fixedPayments: Decimal
    let everydaySpending: Decimal
    /// Left at the month end. Below zero, so much is missing.
    let remaining: Decimal
    /// The day of this month on which the budget runs out.
    let exhaustionDay: Int?
    let savings: Savings?

    struct Step: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case expectedIncome, unsettled, fixedPayments, everydaySpending }

        let kind: Kind
        /// Below zero for what will still be paid.
        let amount: Decimal
    }

    /// How hestia gets from what remains now to the month end. A step of nothing explains nothing.
    var steps: [Step] {
        [
            Step(kind: .expectedIncome, amount: expectedIncome), Step(kind: .unsettled, amount: -unsettled),
            Step(kind: .fixedPayments, amount: -fixedPayments), Step(kind: .everydaySpending, amount: -everydaySpending),
        ].filter { !$0.amount.isZero }
    }

    struct Savings: Equatable, Sendable {
        struct Share: Identifiable, Equatable, Sendable {
            let holder: BudgetMoney.Holder?
            let spare: Decimal?

            var id: String { holder?.key ?? "" }
        }

        /// Below zero, so much is missing on the accounts. Nil while a balance or a card limit isn't known.
        let spare: Decimal?
        /// A balance is old, or an account or a card limit is left out.
        let isIncomplete: Bool
        let shares: [Share]

        var isMissing: Bool { spare.map { $0 < 0 } == true }
        /// The title says whether it is missing, so the amount has no sign.
        var amount: Decimal? { spare?.magnitude }

        /// Below a title about missing money, a plus marks what somebody has to spare.
        func needsPlus(_ share: Share) -> Bool { isMissing && (share.spare ?? 0) > 0 }

        /// Without any holder there is only the total.
        var showsShares: Bool { shares.contains { $0.holder != nil } }
    }

    /// What the month's answer says about its forecast.
    enum State: Equatable, Sendable {
        /// hestia is older than 0.111.0 and sends its earlier pace only.
        case notOffered
        /// An earlier month, or one without a budget.
        case none
        case tooLittleHistory
        case available(BudgetForecast)
    }

    /// The first version with a forecast. An older hestia refuses a request that names it.
    static let contractVersion = "0.111.0"
    static let versionRefusal = "budget_analytics_contract_version_invalid"
}

extension BudgetForecast {
    init(wire: BudgetAnalyticsMonthlyBudgetWire.Forecast) throws {
        status = switch wire.status {
        case "within_budget": .withinBudget
        case "runs_out": .runsOut
        case "already_reached": .alreadyReached
        case "no_budget": .noBudget
        default: .other
        }
        expectedIncome = try BudgetWire.decimal(wire.expectedIncome)
        unsettled = try BudgetWire.decimal(wire.unsettled.amount)
        fixedPayments = try BudgetWire.decimal(wire.fixed.budgetAmount)
        everydaySpending = try BudgetWire.decimal(wire.everyday.expected)
        remaining = try BudgetWire.decimal(wire.monthEnd.remaining)
        // A date of this month, as 2026-12-28.
        exhaustionDay = wire.runsOutOn.flatMap { Int($0.suffix(2)) }
        savings = try wire.savings.map(Savings.init(wire:))
    }
}

private extension BudgetForecast.Savings {
    init(wire: BudgetAnalyticsMonthlyBudgetWire.Savings) throws {
        spare = try wire.spare.map(BudgetWire.decimal)
        isIncomplete = wire.status == "partial" || wire.spare == nil
        shares = try wire.holders.map { share in
            try Share(
                holder: share.holder.map(BudgetMoney.Holder.init(wire:)), spare: share.spare.map(BudgetWire.decimal)
            )
        }
    }
}

extension BudgetForecast.State {
    init(wire: BudgetAnalyticsMonthlyBudgetWire) throws {
        self = switch wire.forecast {
        case nil: .notOffered
        case .some(let forecast?): .available(try BudgetForecast(wire: forecast))
        case .some(nil) where wire.period == wire.currentMonth && wire.summary != nil: .tooLittleHistory
        case .some(nil): .none
        }
    }
}

/// The month as Vesta reads it. The pinned contract doesn't have `forecast` yet (hestia #561, 0.111.0).
struct BudgetAnalyticsMonthlyBudgetWire: Codable, Hashable, Sendable {
    struct Unsettled: Codable, Hashable, Sendable {
        let amount: String
    }

    struct Fixed: Codable, Hashable, Sendable {
        let budgetAmount: String

        private enum CodingKeys: String, CodingKey {
            case budgetAmount = "budget_amount"
        }
    }

    struct Everyday: Codable, Hashable, Sendable {
        let expected: String
    }

    struct MonthEnd: Codable, Hashable, Sendable {
        let remaining: String
    }

    struct Share: Codable, Hashable, Sendable {
        let holder: BudgetAnalyticsMoneyWire.Holder?
        let spare: String?
    }

    struct Savings: Codable, Hashable, Sendable {
        let status: String
        let spare: String?
        let holders: [Share]
    }

    struct Forecast: Codable, Hashable, Sendable {
        let status: String
        let expectedIncome: String
        let unsettled: Unsettled
        let fixed: Fixed
        let everyday: Everyday
        let monthEnd: MonthEnd
        let runsOutOn: String?
        let savings: Savings?

        private enum CodingKeys: String, CodingKey {
            case status, expectedIncome = "expected_income", unsettled, fixed, everyday, monthEnd = "month_end"
            case runsOutOn = "runs_out_on", savings
        }
    }

    let period: String
    let currentMonth: String
    let currency: String
    let availableCurrencies: [String]
    let coverage: Components.Schemas.BudgetAnalyticsMonthlyBudgetCoverage
    let categorySpend: [Components.Schemas.BudgetAnalyticsMonthlyBudgetCategorySpend]
    let summary: Components.Schemas.BudgetAnalyticsMonthlyBudgetSummary?
    let pace: Components.Schemas.BudgetAnalyticsMonthlyBudgetPace?
    /// The outer nil is an answer without the field, the inner one an explicit null.
    let forecast: Forecast??

    private enum CodingKeys: String, CodingKey {
        case period, currentMonth = "current_month", currency, availableCurrencies = "available_currencies"
        case coverage, categorySpend = "category_spend", summary, pace, forecast
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        period = try values.decode(String.self, forKey: .period)
        currentMonth = try values.decode(String.self, forKey: .currentMonth)
        currency = try values.decode(String.self, forKey: .currency)
        availableCurrencies = try values.decode([String].self, forKey: .availableCurrencies)
        coverage = try values.decode(Components.Schemas.BudgetAnalyticsMonthlyBudgetCoverage.self, forKey: .coverage)
        categorySpend = try values.decode(
            [Components.Schemas.BudgetAnalyticsMonthlyBudgetCategorySpend].self, forKey: .categorySpend
        )
        summary = try values.decodeIfPresent(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetSummary.self, forKey: .summary
        )
        pace = try values.decodeIfPresent(Components.Schemas.BudgetAnalyticsMonthlyBudgetPace.self, forKey: .pace)
        forecast = values.contains(.forecast)
            ? .some(try values.decodeIfPresent(Forecast.self, forKey: .forecast)) : nil
    }
}
