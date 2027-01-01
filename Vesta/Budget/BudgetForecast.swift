import Foundation

/// The rest of the month at the present pace, and how far the current accounts go in it.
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
            let leftNow: Decimal?
            let stillToPay: Decimal?
            /// What is left of both at the month end. Below zero it is only a forecast.
            let spare: Decimal?

            var id: String { holder?.key ?? "" }
        }

        /// The accounts on every day until the month ends, with the expected income and everyday spending within the budget.
        struct Outlook: Equatable, Sendable {
            let lowest: Decimal
            /// The first day with the lowest balance. It can come before an income, so the amounts below needn't add up to it.
            let lowestOn: Date
            let expectedIncome: Decimal?
            let rentCover: Decimal?
            let everydaySpending: Decimal?
            /// What is missing is less than one day of everyday spending.
            let isMinor: Bool
        }

        enum Advice: Equatable, Sendable {
            /// So much is missing on that day. The sentence says so, and the amount has no sign.
            case shortfall(Decimal, on: Date, isMinor: Bool)
            case noTransfer
        }

        /// On the current accounts now, after card debt and without income for the next month.
        /// Nil while a balance or a card limit isn't known.
        let leftNow: Decimal?
        /// Everyday spending and fixed payments that still leave the accounts this month.
        let stillToPay: Decimal?
        /// Left on the last day of the month without further income. Below zero it is only a forecast.
        let forecast: Decimal?
        /// Above zero, so much can go to savings. Below zero it is missing, but only with an outlook.
        let spare: Decimal?
        /// Nil before 0.141.0, and while a balance isn't known.
        let outlook: Outlook?
        /// A balance is old, or an account or a card limit is left out.
        let isIncomplete: Bool
        let shares: [Share]

        var canBeSaved: Bool { spare.map { $0 > 0 } == true }

        /// Before 0.141.0 `spare` is the forecast itself, so below zero it doesn't say that money is missing.
        var advice: Advice? {
            guard let spare, let outlook, spare <= 0 else { return nil }
            return spare.isZero ? .noTransfer : .shortfall(-spare, on: outlook.lowestOn, isMinor: outlook.isMinor)
        }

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

    /// The first version with the savings runway. An older hestia refuses a request that names it.
    static let contractVersion = "0.142.0"
    /// What an older hestia is asked for then, one after the other: the first version with an outlook for the accounts,
    /// the first one with a forecast, and no version.
    static let olderContractVersions: [String?] = ["0.141.0", "0.111.0", nil]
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
        leftNow = try wire.leftNow.map(BudgetWire.decimal)
        stillToPay = try wire.stillToPay.map(BudgetWire.decimal)
        spare = try wire.spare.map(BudgetWire.decimal)
        if let atPace = wire.atPace {
            forecast = try atPace.map(BudgetWire.decimal)
            outlook = try Outlook(wire: wire)
        } else {
            // An older hestia doesn't send it. No other figure is worked out here.
            forecast = if let leftNow, let stillToPay { leftNow - stillToPay } else { nil }
            outlook = nil
        }
        isIncomplete = wire.status == "partial" || leftNow == nil || spare == nil
        shares = try wire.holders.map { share in
            try Share(
                holder: share.holder.map(BudgetMoney.Holder.init(wire:)),
                leftNow: share.leftNow.map(BudgetWire.decimal), stillToPay: share.stillToPay.map(BudgetWire.decimal),
                spare: share.spare.map(BudgetWire.decimal)
            )
        }
    }
}

private extension BudgetForecast.Savings.Outlook {
    init?(wire: BudgetAnalyticsMonthlyBudgetWire.Savings) throws {
        // Every amount is read first: a bad one is an error, also where the card would show nothing of it.
        let inBudget = try wire.inBudget.map(BudgetWire.decimal)
        // An amount of nothing explains nothing.
        expectedIncome = try wire.expectedIncome.map(BudgetWire.decimal).flatMap { $0.isZero ? nil : $0 }
        rentCover = try wire.rentCover.map(BudgetWire.decimal).flatMap { $0.isZero ? nil : $0 }
        everydaySpending = try wire.everydayInBudget.map(BudgetWire.decimal)
        guard let inBudget, let day = wire.lowestOn.flatMap(BudgetWire.day) else { return nil }
        lowest = inBudget
        lowestOn = day
        isMinor = wire.shortfallIsMinor == true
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

/// The month as Vesta reads it. The generator would drop the nullable `forecast` (from 0.111.0).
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
        let leftNow: String?
        let stillToPay: String?
        let spare: String?

        private enum CodingKeys: String, CodingKey {
            case holder, leftNow = "left_now", stillToPay = "still_to_pay", spare
        }
    }

    struct Savings: Codable, Hashable, Sendable {
        let status: String
        let leftNow: String?
        let stillToPay: String?
        let spare: String?
        let holders: [Share]
        /// From 0.141.0. The outer nil is an older answer, the inner one an explicit null.
        let atPace: String??
        let inBudget: String?
        let lowestOn: String?
        let shortfallIsMinor: Bool?
        let expectedIncome: String?
        let rentCover: String?
        let everydayInBudget: String?

        private enum CodingKeys: String, CodingKey {
            case status, leftNow = "left_now", stillToPay = "still_to_pay", spare, holders
            case atPace = "at_pace", inBudget = "in_budget", lowestOn = "lowest_on"
            case shortfallIsMinor = "shortfall_is_minor", expectedIncome = "expected_income"
            case rentCover = "rent_cover", everydayInBudget = "everyday_in_budget"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            status = try values.decode(String.self, forKey: .status)
            leftNow = try values.decodeIfPresent(String.self, forKey: .leftNow)
            stillToPay = try values.decodeIfPresent(String.self, forKey: .stillToPay)
            spare = try values.decodeIfPresent(String.self, forKey: .spare)
            holders = try values.decode([Share].self, forKey: .holders)
            atPace = values.contains(.atPace) ? .some(try values.decodeIfPresent(String.self, forKey: .atPace)) : nil
            inBudget = try values.decodeIfPresent(String.self, forKey: .inBudget)
            lowestOn = try values.decodeIfPresent(String.self, forKey: .lowestOn)
            shortfallIsMinor = try values.decodeIfPresent(Bool.self, forKey: .shortfallIsMinor)
            expectedIncome = try values.decodeIfPresent(String.self, forKey: .expectedIncome)
            rentCover = try values.decodeIfPresent(String.self, forKey: .rentCover)
            everydayInBudget = try values.decodeIfPresent(String.self, forKey: .everydayInBudget)
        }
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
    /// From 0.142.0, and only for the current month.
    let savingsRunway: SavingsRunway?

    private enum CodingKeys: String, CodingKey {
        case period, currentMonth = "current_month", currency, availableCurrencies = "available_currencies"
        case coverage, categorySpend = "category_spend", summary, pace, forecast, savingsRunway = "savings_runway"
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
        savingsRunway = try values.decodeIfPresent(SavingsRunway.self, forKey: .savingsRunway)
    }
}
