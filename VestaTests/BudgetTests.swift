import os
import XCTest
import Foundation
import HTTPTypes
import OpenAPIRuntime
import SwiftUI
import UIKit
@testable import Vesta

private enum BudgetFixtures {
    static let origin = URL(string: "https://hestia.example")!
    static let owner = Capabilities(user: "u", ownBudget: .init(
        permissions: [.budgetView], canView: true, canUseReceipts: false, canManageDevices: true
    ))
    static let features = ServerFeatures(authContract: 2, features: [.capabilities, .deviceExchange, .budgetNativeRead],
                                        qrOrigin: nil, isLegacy: false)
    static let ownerKey = String(repeating: "a", count: 43)

    static func device(permissions: [Permission] = [.budgetView], scope: DeviceTokenScope = .device) -> StoredReceiptDeviceToken {
        let issued = permissions.map(\.rawValue)
        return .init(server: origin, provenance: .exchanged, actor: "u", owner: "u", ownerKey: ownerKey,
                     issuedPermissions: issued, lastUsableCeiling: issued, deviceScope: scope, credential: fakeDeviceToken)
    }

    @MainActor
    static func paired(_ sessionStore: CredentialSessionStore,
                       device: StoredReceiptDeviceToken = device(),
                       onLoad: @escaping () -> Void = {}) -> ReceiptPairing {
        let store = MemoryDeviceTokenStore(device)
        store.onLoad = onLoad
        let pairing = ReceiptPairing(store: store, serverURL: { origin })
        pairing.bindSessionStore(sessionStore)
        pairing.setServerFeatures(features, capabilities: owner)
        return pairing
    }

    static func monthly(
        period: String = "2026-11",
        currentMonth: String? = "2026-11",
        currency: String = "PLN",
        availableCurrencies: [String] = ["PLN", "EUR"],
        ledgerAsOf: Date? = Date(timeIntervalSince1970: 1_795_557_000),
        spent: Decimal = 500,
        categories: [BudgetCategory] = []
    ) -> BudgetMonthly {
        BudgetMonthly(
            period: period,
            currentMonth: currentMonth,
            currency: currency,
            availableCurrencies: availableCurrencies,
            ledgerAsOf: ledgerAsOf,
            summary: BudgetSummary(startBudget: 2_000, spent: spent, remaining: 2_000 - spent),
            pace: nil,
            categories: categories
        )
    }

    static func page(_ transactions: [BudgetTransaction] = [], nextCursor: String? = nil, total: Int? = nil) -> BudgetTransactionPage {
        BudgetTransactionPage(
            transactions: transactions,
            nextCursor: nextCursor,
            filteredTotal: total ?? transactions.count
        )
    }

    static func transaction(_ id: String, amount: Decimal = 1) -> BudgetTransaction {
        BudgetTransaction(
            id: "acc\u{1f}\(id)", accountID: "acc", entryReference: id,
            amount: amount, creditDebitIndicator: .dbit, currency: "PLN", bookingDate: nil,
            payee: nil, details: nil, categoryID: nil, kind: "purchase", receipt: nil
        )
    }

    static let status = BudgetStatus(dataAsOf: Date(timeIntervalSince1970: 300))

    static func overview(period: String = "2026-11", currency: String = "PLN", spent: Decimal = 500) -> BudgetOverview {
        BudgetOverview(
            period: period,
            currencies: [BudgetCurrencyTotal(currency: currency, expenses: spent + 100, refunds: 100, netSpending: spent, income: 2_000)],
            categories: [BudgetOverviewCategory(
                categoryID: "groceries", name: "Weekly food", isOneOff: false, oneOffKey: nil,
                currency: currency, expenses: spent + 100, refunds: 100, netSpending: spent, archived: false
            )]
        )
    }

    static let categoryCatalog = [BudgetCategoryDefinition(
        id: "groceries", name: "Groceries", displayName: "Weekly food", parentID: nil,
        colorHue: 120, archived: false, translations: ["en": "Groceries", "pl": "Spożywcze"]
    )]

    static let chartSeries = BudgetChartSeries(
        daily: [BudgetChartPoint(date: "2026-11-24", cumulativeSpent: 500)],
        months: [BudgetChartMonth(period: "2026-11", startBudget: 2_000, spent: 500)]
    )

    static let money = BudgetMoney(sections: [.init(
        kind: .current, totals: [.init(value: 1_200, currency: "PLN")], isIncomplete: false,
        groups: [.init(holder: nil, totals: [], accounts: [.init(
            id: "account-1", kind: .current, bankName: "Example Bank", product: nil, maskedSuffix: "1234",
            amount: .init(value: 1_200, currency: "PLN"), lacksLimit: false, held: nil, fetchedAt: nil, isStale: false,
            holder: nil
        )])]
    )])
}

private let contractVersionHeader = HTTPField.Name("X-Hestia-Contract-Version")!

final class BudgetMappingTests: XCTestCase {
    func testMonthlyMappingPreservesDecimalPrecisionAndNullables() throws {
        let wire = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudget.self,
            from: Data(Self.monthlyJSON.utf8)
        )
        let monthly = try BudgetMonthly(wire: wire)

        XCTAssertEqual(monthly.period, "2026-11")
        XCTAssertEqual(monthly.currentMonth, "2026-11")
        XCTAssertEqual(monthly.currency, "PLN")
        XCTAssertEqual(monthly.availableCurrencies, ["PLN", "EUR"])
        XCTAssertNil(monthly.ledgerAsOf)
        XCTAssertEqual(monthly.summary?.startBudget, Decimal(string: "10000.123456789012345678"))
        XCTAssertEqual(monthly.summary?.spent, Decimal(string: "2345.67"))
        XCTAssertEqual(monthly.pace?.status, .runsOut)
        XCTAssertEqual(monthly.pace?.projectedMonthSpend, Decimal(string: "2250.0625"))
        XCTAssertEqual(monthly.pace?.exhaustionDay, 26)
        XCTAssertEqual(monthly.categories.count, 2)
        XCTAssertEqual(monthly.categories[0].name, "Weekly food")
        XCTAssertFalse(monthly.categories[0].isOneOff)
        XCTAssertNil(monthly.categories[0].oneOffKey)
        XCTAssertEqual(monthly.categories[0].limit?.monthlyLimit, Decimal(string: "960.08"))
        XCTAssertEqual(monthly.categories[0].limit?.percentUsedFloor, Decimal(string: "125.9"))
        XCTAssertTrue(monthly.categories[0].limit?.isOver == true)
        XCTAssertNil(monthly.categories[1].categoryID)
        XCTAssertNil(monthly.categories[1].name)
        XCTAssertNil(monthly.categories[1].limit)
        XCTAssertEqual(monthly.categories[1].id, "uncategorised")
    }

    func testForecastKeepsHestiasFiguresAndWhoseTheyAre() throws {
        let forecast = try XCTUnwrap(forecast(in: month(forecast: Self.forecastJSON)))

        XCTAssertEqual(forecast.status, .withinBudget)
        XCTAssertEqual(forecast.expectedIncome, 250)
        XCTAssertEqual(forecast.unsettled, 120)
        XCTAssertEqual(forecast.fixedPayments, 600, "What the budget loses, not the 1800 that leave the accounts")
        XCTAssertEqual(forecast.everydaySpending, 1_000)
        XCTAssertEqual(forecast.remaining, 3_280)
        XCTAssertNil(forecast.exhaustionDay)
        let savings = try XCTUnwrap(forecast.savings)
        XCTAssertEqual(savings.leftNow, 11_000)
        XCTAssertEqual(savings.stillToPay, 2_800)
        XCTAssertEqual(savings.forecast, 8_200)
        XCTAssertEqual(savings.spare, 8_200)
        XCTAssertTrue(savings.canBeSaved)
        XCTAssertNil(savings.advice)
        XCTAssertNil(savings.outlook)
        XCTAssertFalse(savings.isIncomplete)
        XCTAssertTrue(savings.showsShares)
        XCTAssertEqual(savings.shares.map(\.holder), [.joint, .person("Anna"), .person("Ben"), nil])
        XCTAssertEqual(savings.shares.map(\.leftNow), [4_000, 5_000, -1_000, nil])
        XCTAssertEqual(savings.shares.map(\.stillToPay), [1_800, 500, 500, 0])
        XCTAssertEqual(savings.shares.map(\.spare), [2_200, 4_500, -1_500, nil])
        XCTAssertEqual(Set(savings.shares.map(\.id)).count, 4)
    }

    func testSavingsWithoutAnyHolderHaveOnlyATotal() throws {
        for holders in [[], [["holder": NSNull(), "left_now": "11000", "still_to_pay": "2800", "spare": "8200"]]] {
            let savings = try savings(["holders": holders])
            XCTAssertEqual(savings.spare, 8_200)
            XCTAssertFalse(savings.showsShares)
        }
    }

    func testForecastBelowZeroSaysWhenTheBudgetRunsOut() throws {
        let json = Self.forecastJSON
            .replacingOccurrences(of: #""status":"within_budget""#, with: #""status":"runs_out""#)
            .replacingOccurrences(of: #""remaining":"3280""#, with: #""remaining":"-320.50""#)
            .replacingOccurrences(of: #""runs_out_on":null"#, with: #""runs_out_on":"2026-11-08""#)
        let forecast = try XCTUnwrap(forecast(in: month(forecast: json)))
        XCTAssertEqual(forecast.status, .runsOut)
        XCTAssertEqual(forecast.remaining, Decimal(string: "-320.50"))
        XCTAssertEqual(forecast.exhaustionDay, 8)
    }

    func testForecastToleratesUnknownWordsAndMissingSavings() throws {
        for (raw, status) in [
            ("already_reached", BudgetForecast.Status.alreadyReached), ("no_budget", .noBudget), ("something_new", .other),
        ] {
            let json = Self.forecastJSON.replacingOccurrences(of: "within_budget", with: raw)
            XCTAssertEqual(try forecast(in: month(forecast: json))?.status, status, raw)
        }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.forecastJSON.utf8)) as? [String: Any])
        object["savings"] = NSNull()
        let without = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(try XCTUnwrap(forecast(in: month(forecast: String(decoding: without, as: UTF8.self)))).savings)
    }

    func testTheStepsLeadFromWhatRemainsNowToTheMonthEnd() throws {
        let month = try month(forecast: Self.forecastJSON) {
            $0["summary"] = ["start_budget": "9000", "spent": "4250", "remaining": "4750"]
        }
        let forecast = try XCTUnwrap(forecast(in: month))
        XCTAssertEqual(forecast.steps, [
            .init(kind: .expectedIncome, amount: 250), .init(kind: .unsettled, amount: -120),
            .init(kind: .fixedPayments, amount: -600), .init(kind: .everydaySpending, amount: -1_000),
        ])
        XCTAssertEqual(forecast.steps.reduce(try XCTUnwrap(month.summary).remaining) { $0 + $1.amount }, forecast.remaining)
    }

    func testAStepOfNothingIsLeftOut() throws {
        let json = Self.forecastJSON
            .replacingOccurrences(of: #""expected_income":"250""#, with: #""expected_income":"0.00""#)
            .replacingOccurrences(of: #""amount":"120""#, with: #""amount":"0""#)
        XCTAssertEqual(try forecast(in: month(forecast: json))?.steps.map(\.kind), [.fixedPayments, .everydaySpending])
    }

    /// "Partial" with an amount leaves something out. Without one, a balance or a card limit isn't known.
    func testSavingsSayThatSomethingIsLeftOut() throws {
        let partial = try savings(["status": "partial"])
        XCTAssertEqual(partial.leftNow, 11_000)
        XCTAssertTrue(partial.isIncomplete)

        let unknown = try savings(["left_now": NSNull(), "spare": NSNull()])
        XCTAssertNil(unknown.leftNow)
        XCTAssertEqual(unknown.stillToPay, 2_800)
        XCTAssertNil(unknown.forecast)
        XCTAssertFalse(unknown.canBeSaved)
        XCTAssertTrue(unknown.isIncomplete)
        XCTAssertTrue(try savings(["spare": NSNull()]).isIncomplete)
    }

    func testSavingsWithoutTheAmountsBehindThemAreIncomplete() throws {
        let savings = try savings([
            "left_now": nil, "still_to_pay": nil, "holders": [["holder": ["kind": "joint", "name": NSNull()], "spare": "2200"]],
        ])
        XCTAssertNil(savings.leftNow)
        XCTAssertNil(savings.stillToPay)
        XCTAssertNil(savings.forecast)
        XCTAssertTrue(savings.isIncomplete)
        XCTAssertEqual(savings.shares, [.init(holder: .joint, leftNow: nil, stillToPay: nil, spare: 2_200)])
    }

    /// Before 0.141.0 `spare` is the forecast itself, so below zero it doesn't say that money is missing.
    func testAnOlderForecastBelowZeroIsNoShortfall() throws {
        let savings = try savings(["left_now": "8000", "still_to_pay": "10010", "spare": "-2010"])
        XCTAssertEqual(savings.forecast, -2_010)
        XCTAssertNil(savings.advice)
        XCTAssertFalse(savings.canBeSaved)
        XCTAssertFalse(savings.isIncomplete)
    }

    func testAShortfallHasItsDayAndWhatItIsMadeOf() throws {
        let day = try Date("2026-11-22T00:00:00+01:00", strategy: .iso8601)
        let savings = try savings(Self.shortfall)
        XCTAssertEqual(savings.forecast, -500)
        XCTAssertEqual(savings.advice, .shortfall(100, on: day, isMinor: false), "The sentence says that it is missing")
        XCTAssertFalse(savings.canBeSaved)
        XCTAssertFalse(savings.showsShares)
        XCTAssertEqual(savings.outlook, .init(
            lowest: -100, lowestOn: day, expectedIncome: 450, rentCover: 200, everydaySpending: 400, isMinor: false
        ))
        let minor = try self.savings(Self.shortfall.merging(["shortfall_is_minor": true]) { $1 })
        XCTAssertEqual(minor.advice, .shortfall(100, on: day, isMinor: true))
    }

    func testWithoutAShortfallNoTransferIsNeeded() throws {
        let savings = try savings(Self.noShortfall)
        XCTAssertEqual(savings.forecast, -300)
        XCTAssertEqual(savings.advice, .noTransfer)
        XCTAssertFalse(savings.canBeSaved)
        XCTAssertFalse(savings.showsShares)
        XCTAssertNil(savings.outlook?.expectedIncome, "An amount of nothing explains nothing")
        XCTAssertNil(savings.outlook?.rentCover)
        XCTAssertEqual(savings.outlook?.everydaySpending, 500)
    }

    func testMoneyToSpareNeedsNoAdvice() throws {
        let savings = try savings(["at_pace": "8200", "in_budget": "8500", "lowest_on": "2026-11-30"])
        XCTAssertTrue(savings.canBeSaved)
        XCTAssertNil(savings.advice)
        XCTAssertEqual(savings.outlook?.lowest, 8_500)
        XCTAssertNil(savings.outlook?.everydaySpending, "An optional part")
    }

    /// An explicit null of a newer hestia isn't an older one that lacks the field.
    func testUnknownBalancesHaveNoForecast() throws {
        let savings = try savings(Self.shortfall.merging([
            "left_now": NSNull(), "at_pace": NSNull(), "in_budget": NSNull(), "lowest_on": NSNull(),
        ]) { $1 })
        XCTAssertNil(savings.forecast)
        XCTAssertNil(savings.advice)
        XCTAssertNil(savings.outlook)
        XCTAssertTrue(savings.isIncomplete)
        XCTAssertNil(try self.savings(["at_pace": NSNull()]).forecast, "Both amounts behind it are known")
        XCTAssertNil(try self.savings(Self.shortfall.merging(["lowest_on": "soon"]) { $1 }).advice)
    }

    func testOnlyTheCurrentMonthHasMoneyRemainingNow() throws {
        XCTAssertTrue(try month(forecast: nil).isCurrentMonth)
        XCTAssertFalse(try month(forecast: nil) { $0["current_month"] = "2026-12" }.isCurrentMonth)
    }

    func testAMonthWithoutAForecastSaysWhy() throws {
        XCTAssertEqual(try month(forecast: nil).forecast, .notOffered, "An older hestia doesn't send the field")
        XCTAssertEqual(try month(forecast: "null").forecast, .tooLittleHistory)
        XCTAssertEqual(try month(forecast: "null") { $0["current_month"] = "2026-12" }.forecast, .none)
        XCTAssertEqual(try month(forecast: "null") { $0["summary"] = NSNull() }.forecast, .none)
    }

    func testAForecastWithABadAmountIsRefused() {
        let bad = Self.forecastJSON.replacingOccurrences(of: #""remaining":"3280""#, with: #""remaining":"a lot""#)
        XCTAssertThrowsError(try month(forecast: bad)) { XCTAssertEqual($0 as? BudgetError, .failed) }
        for key in [
            "left_now", "still_to_pay", "spare", "at_pace", "in_budget", "expected_income", "rent_cover", "everyday_in_budget",
        ] {
            XCTAssertThrowsError(try savings(Self.shortfall.merging([key: "a lot"]) { $1 }), key) {
                XCTAssertEqual($0 as? BudgetError, .failed, key)
            }
        }
        for key in ["in_budget", "expected_income", "rent_cover", "everyday_in_budget"] {
            XCTAssertThrowsError(try savings(Self.shortfall.merging([key: "a lot", "lowest_on": NSNull()]) { $1 }), key) {
                XCTAssertEqual($0 as? BudgetError, .failed, key)
            }
        }
        for key in ["left_now", "still_to_pay", "spare"] {
            XCTAssertThrowsError(try savings(["holders": [["holder": NSNull(), key: "a lot"]]]), key) {
                XCTAssertEqual($0 as? BudgetError, .failed, key)
            }
        }
    }

    func testTheSavingsRunwayKeepsHestiasFigures() throws {
        XCTAssertEqual(try runway(), .init(
            status: .available, months: 3, savings: 15_000, balanceDate: BudgetWire.day("2026-11-20"),
            monthlySpending: 5_000, from: BudgetWire.day("2026-08-01"), to: BudgetWire.day("2026-10-01")
        ))
        XCTAssertEqual(try runway(["status": "partial"])?.status, .partial)
    }

    /// What isn't known stays unknown. It is never a zero.
    func testSavingsWithoutAnEstimateSayWhy() throws {
        let noBalance = try XCTUnwrap(runway([
            "status": "no_balance", "savings": NSNull(), "balance_date": NSNull(), "months": NSNull(),
        ]))
        XCTAssertEqual(noBalance.status, .noBalance)
        XCTAssertNil(noBalance.savings)
        XCTAssertNil(noBalance.balanceDate)
        XCTAssertNil(noBalance.formattedMonths(locale: Locale(identifier: "en")))
        XCTAssertEqual(noBalance.monthlySpending, 5_000)

        let noHistory = try XCTUnwrap(runway([
            "status": "no_history", "monthly_spending": NSNull(), "months": NSNull(),
        ]))
        XCTAssertEqual(noHistory.status, .noHistory)
        XCTAssertEqual(noHistory.savings, 15_000)
        XCTAssertNil(noHistory.monthlySpending)
        XCTAssertNil(noHistory.months)

        let noSpending = try XCTUnwrap(runway([
            "status": "no_spending", "monthly_spending": "0.00", "months": NSNull(),
        ]))
        XCTAssertEqual(noSpending.status, .noSpending)
        XCTAssertEqual(noSpending.monthlySpending, 0)
        XCTAssertNil(noSpending.months)
    }

    func testAMonthWithoutASavingsRunway() throws {
        XCTAssertNil(try month(forecast: nil).savingsRunway, "An older hestia doesn't send the field")
        XCTAssertNil(try month(forecast: nil) { $0["savings_runway"] = NSNull() }.savingsRunway)
    }

    func testAnUnknownStatusOfTheRunwayNeedsAnEstimate() throws {
        XCTAssertEqual(try runway(["status": "something_new"])?.status, .partial)
        XCTAssertNil(try runway(["status": "something_new", "months": NSNull()]))
    }

    func testOnlyABadAmountOfTheRunwayIsRefused() throws {
        for key in ["months", "savings", "monthly_spending"] {
            for others: [String: Any] in [[:], ["status": "something_new", "months": NSNull()]] {
                XCTAssertThrowsError(try runway(others.merging([key: "a lot"]) { $1 }), key) {
                    XCTAssertEqual($0 as? BudgetError, .failed, key)
                }
            }
        }
        let withoutDates = try XCTUnwrap(runway(["balance_date": "soon", "from": "soon", "to": "soon"]))
        XCTAssertEqual(withoutDates.months, 3)
        XCTAssertEqual([withoutDates.balanceDate, withoutDates.from, withoutDates.to], [nil, nil, nil])
    }

    /// hestia has rounded the number, so it stays as it is.
    @MainActor func testTheRunwayIsWrittenInTheLanguageOfTheApp() throws {
        let (polish, english) = (Locale(identifier: "pl"), Locale(identifier: "en"))
        for (months, inPolish, inEnglish) in [("3.0", "3,0", "3.0"), ("12.5", "12,5", "12.5")] {
            let runway = try XCTUnwrap(runway(["months": months]))
            XCTAssertEqual(runway.formattedMonths(locale: polish), inPolish)
            XCTAssertEqual(runway.formattedMonths(locale: english), inEnglish)
        }
        for (from, to, inPolish, inEnglish) in [
            ("2026-10", "2026-12", ["paź 2026", "gru 2026"], ["Oct 2026", "Dec 2026"]),
            ("2026-11", "2027-01", ["lis 2026", "sty 2027"], ["Nov 2026", "Jan 2027"]),
        ] {
            let runway = try XCTUnwrap(runway(["from": from, "to": to]))
            let months = [runway.from, runway.to].compactMap { $0 }
            XCTAssertEqual(months.map { BudgetStore.shortMonthTitle(for: $0, locale: polish) }, inPolish)
            XCTAssertEqual(months.map { BudgetStore.shortMonthTitle(for: $0, locale: english) }, inEnglish)
        }
    }

    /// The fixture's month with this value of `forecast`, or without the field.
    private func month(forecast: String?, change: (inout [String: Any]) -> Void = { _ in }) throws -> BudgetMonthly {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.monthlyJSON.utf8)) as? [String: Any])
        if let forecast {
            object["forecast"] = try JSONSerialization.jsonObject(with: Data(forecast.utf8), options: .fragmentsAllowed)
        }
        change(&object)
        let data = try JSONSerialization.data(withJSONObject: object)
        return try BudgetMonthly(wire: JSONDecoder().decode(Components.Schemas.BudgetAnalyticsMonthlyBudget.self, from: data))
    }

    private func forecast(in month: BudgetMonthly) -> BudgetForecast? {
        guard case .available(let forecast) = month.forecast else { return nil }
        return forecast
    }

    /// Savings as hestia sends them from contract 0.141.0 on.
    private static var shortfall: [String: Any?] { [
        "left_now": "500", "still_to_pay": "1000", "at_pace": "-500", "in_budget": "-100", "lowest_on": "2026-11-22",
        "spare": "-100", "expected_income": "450", "rent_cover": "200", "everyday_in_budget": "400", "holders": [String](),
    ] }
    private static var noShortfall: [String: Any?] { [
        "left_now": "500", "still_to_pay": "800", "at_pace": "-300", "in_budget": "0", "lowest_on": "2026-11-30",
        "spare": "0", "expected_income": "0", "rent_cover": "0.00", "everyday_in_budget": "500", "holders": [String](),
    ] }

    /// The fixture's savings with these values. Nil leaves a key out.
    private func savings(_ values: [String: Any?]) throws -> BudgetForecast.Savings {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.forecastJSON.utf8)) as? [String: Any])
        var savings = try XCTUnwrap(object["savings"] as? [String: Any])
        for (key, value) in values { savings[key] = value }
        object["savings"] = savings
        let month = try month(forecast: String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        return try XCTUnwrap(forecast(in: month)?.savings)
    }

    /// An available estimate as hestia sends it from contract 0.142.0 on, with these values instead.
    private func runway(_ values: [String: Any] = [:]) throws -> BudgetSavingsRunway? {
        let available: [String: Any] = [
            "status": "available", "savings": "15000", "balance_date": "2026-11-20", "monthly_spending": "5000",
            "months": "3.0", "from": "2026-08", "to": "2026-10",
        ]
        return try month(forecast: nil) { $0["savings_runway"] = available.merging(values) { $1 } }.savingsRunway
    }

    func testCategoryDisplayedSpendingUsesTheLimitBasisForOneOffAndChildSpending() {
        let cases: [(name: String, direct: Decimal, limit: Decimal, overBy: Decimal, percent: Decimal, used: Decimal)] = [
            ("Separate one-off", 20, 100, 20, 120, 120),
            ("Child category", 0, 30, 20, 166, 50),
        ]
        for item in cases {
            let limit = BudgetCategoryLimit(
                monthlyLimit: item.limit, remaining: 0, overBy: item.overBy,
                percentUsedFloor: item.percent, warningPercent: 80, status: .exceeded
            )
            let category = BudgetCategory(
                categoryID: "fixture-category", name: item.name, expenses: item.direct, refunds: 0,
                netSpending: item.direct, limit: limit
            )
            XCTAssertEqual(category.displayedSpending, item.used, item.name)
        }
    }

    func testCategoryDisplayedSpendingPreservesNegativeLimitUsageFromRefunds() throws {
        let remaining = try XCTUnwrap(Decimal(string: "60.25", locale: Locale(identifier: "en_US_POSIX")))
        let refundNet = try XCTUnwrap(Decimal(string: "-10.25", locale: Locale(identifier: "en_US_POSIX")))
        let limit = BudgetCategoryLimit(
            monthlyLimit: 50, remaining: remaining, overBy: 0, percentUsedFloor: 0,
            warningPercent: 80, status: .within
        )
        let category = BudgetCategory(
            categoryID: "fixture-parent", name: "Parent with child refund", expenses: 0, refunds: 0,
            netSpending: 0, limit: limit
        )
        XCTAssertEqual(category.displayedSpending, refundNet)
    }

    func testCategoriesAreOrderedByTheAmountTheirRowsShow() {
        func category(_ name: String, direct: Decimal, limitUsed: Decimal? = nil) -> BudgetCategory {
            BudgetCategory(
                categoryID: name, name: name, expenses: direct, refunds: 0, netSpending: direct,
                limit: limitUsed.map {
                    BudgetCategoryLimit(
                        monthlyLimit: 100, remaining: 100 - $0, overBy: 0, percentUsedFloor: $0,
                        warningPercent: 80, status: .within
                    )
                }
            )
        }
        let monthly = BudgetMonthly(
            period: "2030-04", currency: "PLN", availableCurrencies: ["PLN"], summary: nil, pace: nil,
            categories: [
                category("refund", direct: -5), category("direct", direct: 40), category("first of two", direct: 10),
                category("second of two", direct: 10), category("limit with its children", direct: 1, limitUsed: 60),
            ]
        )
        XCTAssertEqual(
            monthly.categoriesBySpending.map(\.name),
            ["limit with its children", "direct", "first of two", "second of two", "refund"]
        )
    }

    func testMonthlyMappingReadsCoverageLedgerAsOf() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.monthlyJSON.utf8)) as? [String: Any])
        var coverage = try XCTUnwrap(object["coverage"] as? [String: Any])
        coverage["ledger_as_of"] = 1_795_557_123.5
        object["coverage"] = coverage
        let data = try JSONSerialization.data(withJSONObject: object)
        let wire = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsMonthlyBudget.self, from: data)
        let monthly = try BudgetMonthly(wire: wire)

        XCTAssertEqual(monthly.ledgerAsOf, Date(timeIntervalSince1970: 1_795_557_123.5))
    }

    func testOneOffCategoryKeepsOneOffKeyIdentityAndHasNoDrillDown() throws {
        let keyA = String(repeating: "a", count: 64)
        let keyB = String(repeating: "b", count: 64)
        let keyC = String(repeating: "c", count: 64)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.monthlyJSON.utf8)) as? [String: Any])
        object["category_spend"] = [
            [
                "category_id": "groceries", "name": "Groceries", "display_label": NSNull(), "display_name": NSNull(),
                "archived": false, "color_hue": NSNull(), "one_off": false, "one_off_key": NSNull(),
                "expenses": "100.00", "refunds": "0", "net_spending": "100.00", "limit": NSNull(),
            ],
            [
                "category_id": "groceries", "name": "Bulk pantry", "display_label": NSNull(), "display_name": NSNull(),
                "archived": false, "color_hue": NSNull(), "one_off": true, "one_off_key": keyA,
                "expenses": "50.00", "refunds": "0", "net_spending": "50.00", "limit": NSNull(),
            ],
            [
                "category_id": "groceries", "name": "Party supplies", "display_label": NSNull(), "display_name": NSNull(),
                "archived": false, "color_hue": NSNull(), "one_off": true, "one_off_key": keyB,
                "expenses": "25.00", "refunds": "0", "net_spending": "25.00", "limit": NSNull(),
            ],
            [
                "category_id": NSNull(), "name": "One-off gift", "display_label": NSNull(), "display_name": NSNull(),
                "archived": false, "color_hue": NSNull(), "one_off": true, "one_off_key": keyC,
                "expenses": "10.00", "refunds": "0", "net_spending": "10.00", "limit": NSNull(),
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let wire = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsMonthlyBudget.self, from: data)
        let monthly = try BudgetMonthly(wire: wire)

        XCTAssertEqual(monthly.categories.count, 4)
        XCTAssertEqual(Set(monthly.categories.map(\.id)).count, 4)
        XCTAssertEqual(monthly.categories[0].id, "groceries")
        XCTAssertFalse(monthly.categories[0].isOneOff)
        XCTAssertEqual(monthly.categories[1].id, keyA)
        XCTAssertEqual(monthly.categories[1].oneOffKey, keyA)
        XCTAssertEqual(monthly.categories[1].categoryID, "groceries")
        XCTAssertTrue(monthly.categories[1].isOneOff)
        XCTAssertEqual(monthly.categories[1].displayedSpending, 50)
        XCTAssertEqual(monthly.categories[2].id, keyB)
        XCTAssertEqual(monthly.categories[2].oneOffKey, keyB)
        XCTAssertTrue(monthly.categories[2].isOneOff)
        XCTAssertEqual(monthly.categories[3].id, keyC)
        XCTAssertNil(monthly.categories[3].categoryID)
        XCTAssertTrue(monthly.categories[3].isOneOff)
    }

    func testMonthlyMappingHandlesMissingSummaryAndPace() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.monthlyJSON.utf8)) as? [String: Any])
        object["summary"] = NSNull()
        object["pace"] = NSNull()
        let data = try JSONSerialization.data(withJSONObject: object)
        let wire = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsMonthlyBudget.self, from: data)
        let monthly = try BudgetMonthly(wire: wire)
        XCTAssertNil(monthly.summary)
        XCTAssertNil(monthly.pace)
    }

    func testTransactionMappingPreservesAmountAndNullableDates() throws {
        let wire = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsTransactions.self,
            from: Data(Self.transactionsJSON.utf8)
        )
        let page = try BudgetTransactionPage(wire: wire)
        let transaction = try XCTUnwrap(page.transactions.first)

        XCTAssertEqual(page.nextCursor, "next-page")
        XCTAssertEqual(page.filteredTotal, 7)
        XCTAssertEqual(transaction.amount, Decimal(string: "12.340000000000000001"))
        XCTAssertEqual(transaction.signedAmount, Decimal(string: "-12.340000000000000001"))
        XCTAssertEqual(transaction.bookingDate, "2026-11-20")
        XCTAssertEqual(transaction.payee, "Shop")
        XCTAssertEqual(transaction.details, "Groceries · Card purchase")
        XCTAssertEqual(transaction.categoryID, "groceries")
        XCTAssertEqual(transaction.id, "acc\u{1f}tx-1")
        XCTAssertNil(transaction.receipt)
    }

    @MainActor
    func testTransactionReceiptChipShowsIssuerAndFormattedReceiptAmount() throws {
        let data = try Self.transactionsData(receipt: Self.transactionReceiptObject())
        let page = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsTransactions.self, from: data)
        XCTAssertEqual(page.transactions.first?.receipt?.receiptId, Self.transactionReceiptObject()["receipt_id"] as? String)
        let transaction = try XCTUnwrap(BudgetTransactionPage(wire: page).transactions.first)
        let receipt = try XCTUnwrap(transaction.receipt)
        XCTAssertEqual(receipt.shopName, "Test issuer")
        XCTAssertEqual(receipt.total, Decimal(string: "74.50"))
        XCTAssertEqual(receipt.currency, "USD")
        XCTAssertEqual(receipt.status, .confirmed)

        let chip = try XCTUnwrap(BudgetTransactionReceiptChip(receipt: receipt, locale: Locale(identifier: "en_US")))
        XCTAssertEqual(chip.text, "🧾 Test issuer · $74.50")
        XCTAssertFalse(chip.needsReview)
    }

    @MainActor
    func testTransactionReceiptChipWithNullDetailsShowsOnlyIcon() throws {
        var receipt = Self.transactionReceiptObject()
        for key in ["shop_name", "total", "currency"] { receipt[key] = NSNull() }
        let transaction = try Self.decodeTransaction(receipt: receipt)
        let chip = try XCTUnwrap(BudgetTransactionReceiptChip(receipt: transaction.receipt, locale: Locale(identifier: "en_US")))
        XCTAssertEqual(chip.text, "🧾")
        XCTAssertFalse(chip.needsReview)
    }

    @MainActor
    func testTransactionReceiptChipShowsAmountWithoutIssuerAndUsesReviewVariant() throws {
        var receipt = Self.transactionReceiptObject(status: "needs_review")
        receipt["shop_name"] = NSNull()
        let transaction = try Self.decodeTransaction(receipt: receipt)
        XCTAssertEqual(transaction.receipt?.status, .needsReview)
        let chip = try XCTUnwrap(BudgetTransactionReceiptChip(receipt: transaction.receipt, locale: Locale(identifier: "en_US")))
        XCTAssertEqual(chip.text, "🧾 $74.50")
        XCTAssertTrue(chip.needsReview)
    }

    @MainActor
    func testTransactionReceiptChipIsAbsentWhenReceiptIsOmittedOrNull() throws {
        for receipt: Any? in [nil, NSNull()] {
            let transaction = try Self.decodeTransaction(receipt: receipt)
            XCTAssertNil(transaction.receipt)
            XCTAssertNil(BudgetTransactionReceiptChip(receipt: transaction.receipt, locale: Locale(identifier: "en_US")))
        }
    }

    static func transactionReceiptObject(status: String = "confirmed") -> [String: Any] {
        [
            "receipt_id": "00000000-0000-0000-0000-000000000001", "shop_name": "Test issuer",
            "total": "74.50", "currency": "USD", "status": status,
        ]
    }

    static func decodeTransaction(receipt: Any?) throws -> BudgetTransaction {
        let data = try transactionsData(receipt: receipt)
        let page = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsTransactions.self, from: data)
        return try XCTUnwrap(BudgetTransactionPage(wire: page).transactions.first)
    }

    static func transactionsData(receipt: Any?) throws -> Data {
        let row: [String: Any] = receipt.map { ["receipt": $0] } ?? [:]
        return try transactionsData(rows: [row])
    }

    static func transactionsData(rows: [[String: Any]]) throws -> Data {
        var page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transactionsJSON.utf8)) as? [String: Any])
        let base = try XCTUnwrap((page["transactions"] as? [[String: Any]])?.first)
        page["transactions"] = rows.map { base.merging($0) { _, value in value } }
        return try JSONSerialization.data(withJSONObject: page)
    }

    func testStatusMappingUsesLatestSuccessfulComponentUpdate() throws {
        let wire = try JSONDecoder().decode(Components.Schemas.BudgetStatus.self, from: Data(Self.statusJSON.utf8))
        XCTAssertEqual(BudgetStatus(wire: wire).dataAsOf, Date(timeIntervalSince1970: 300))
        let empty = try JSONDecoder().decode(Components.Schemas.BudgetStatus.self, from: Data(#"{"status":[]}"#.utf8))
        XCTAssertNil(BudgetStatus(wire: empty).dataAsOf)
    }

    func testOverviewMappingPreservesDecimalsAndCategoryNames() throws {
        let wire = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsOverview.self, from: Data(Self.overviewJSON.utf8))
        let overview = try BudgetOverview(wire: wire)

        XCTAssertEqual(overview.period, "2026-11")
        XCTAssertEqual(overview.currencies.count, 1)
        XCTAssertEqual(overview.currencies[0].netSpending, Decimal(string: "500.123456789012345678"))
        XCTAssertEqual(overview.currencies[0].income, Decimal(string: "2000.00"))
        XCTAssertEqual(overview.categories.count, 1)
        XCTAssertEqual(overview.categories[0].id, "groceries:PLN")
        XCTAssertEqual(overview.categories[0].name, "Weekly food")
        XCTAssertEqual(overview.categories[0].netSpending, Decimal(string: "500.123456789012345678"))
    }

    func testMonthlyCategoryOneOffAbsentTrueFalseAndRejectsNull() throws {
        let base: [String: Any] = [
            "archived": false, "expenses": "1.00", "refunds": "0", "net_spending": "1.00",
            "one_off_key": NSNull(),
        ]
        func decode(_ oneOff: Any?) throws -> Components.Schemas.BudgetAnalyticsMonthlyBudgetCategorySpend {
            var object = base
            if let oneOff { object["one_off"] = oneOff }
            return try JSONDecoder().decode(
                Components.Schemas.BudgetAnalyticsMonthlyBudgetCategorySpend.self,
                from: try JSONSerialization.data(withJSONObject: object)
            )
        }

        let absent = try decode(nil)
        XCTAssertFalse(absent.oneOff)
        XCTAssertNil(absent.oneOffKey)
        XCTAssertTrue(try decode(true).oneOff)
        XCTAssertFalse(try decode(false).oneOff)
        XCTAssertThrowsError(try decode(NSNull()))
    }

    func testOverviewOneOffCategoryUsesFallbackIdentityAndKeepsArchived() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.overviewJSON.utf8)) as? [String: Any])
        var category = try XCTUnwrap((object["categories"] as? [[String: Any]])?.first)
        category["one_off"] = true
        category["one_off_key"] = NSNull()
        category["archived"] = true
        object["categories"] = [category]

        let wire = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsOverview.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        let decoded = try BudgetOverview(wire: wire).categories[0]
        XCTAssertTrue(decoded.isOneOff)
        XCTAssertEqual(decoded.id, "one-off:groceries:Weekly food:PLN")
        XCTAssertTrue(decoded.archived)
    }

    func testCategoryCatalogMappingPreservesNullableMetadataAndTranslations() throws {
        let wire = try JSONDecoder().decode(Components.Schemas.BudgetAnalyticsCategories.self, from: Data(Self.categoriesJSON.utf8))
        let categories = wire.categories.map(BudgetCategoryDefinition.init(wire:))

        XCTAssertEqual(categories.count, 1)
        XCTAssertEqual(categories[0].id, "groceries")
        XCTAssertEqual(categories[0].title, "Weekly food")
        XCTAssertNil(categories[0].parentID)
        XCTAssertEqual(categories[0].colorHue, 120)
        XCTAssertEqual(categories[0].translations["pl"], "Spożywcze")
    }

    func testChartsMappingPreservesNullableSeriesAndDecimalPoints() throws {
        let wire = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetCharts.self,
            from: Data(Self.chartsJSON.utf8)
        )
        XCTAssertEqual(wire.budget.period, "2026-11")
        let charts = try BudgetChartSeries(wire: try XCTUnwrap(wire.series))

        XCTAssertEqual(charts.daily.count, 1)
        XCTAssertEqual(charts.daily[0].cumulativeSpent, Decimal(string: "500.123456789012345678"))
        XCTAssertEqual(charts.months.map(\.period), ["2026-10", "2026-11"])
        XCTAssertEqual(charts.months[1].startBudget, Decimal(string: "2000.00"))

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.chartsJSON.utf8)) as? [String: Any])
        object["series"] = NSNull()
        let nullSeries = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetCharts.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(nullSeries.series)
    }

    func testMoneyIsGroupedByKindAndHolderWithHestiasTotals() throws {
        let money = try decodeMoney(Self.moneyJSON)

        XCTAssertEqual(money.sections.map(\.kind), [.current, .creditCard, .savings, .other])
        let current = money.sections[0]
        // The totals are hestia's: they differ here from what the accounts would add up to.
        XCTAssertEqual(current.totals, [.init(value: 9_000.5, currency: "PLN"), .init(value: 70, currency: "EUR")])
        XCTAssertTrue(current.isIncomplete)
        XCTAssertTrue(current.showsHolders)
        XCTAssertEqual(current.groups.map(current.showsSubtotal(of:)), [false, true, false, false])
        XCTAssertEqual(current.groups.map(\.holder), [.joint, .person("Ola"), .person("Jan"), nil])
        XCTAssertEqual(current.groups.map(\.totals), [
            [.init(value: 5_000, currency: "PLN")],
            [.init(value: 3_000.5, currency: "PLN"), .init(value: 70, currency: "EUR")],
            [.init(value: 1_000, currency: "PLN")],
            [],
        ])
        XCTAssertEqual(current.groups.map { $0.accounts.map(\.id) }, [["joint"], ["ola", "ola-eur"], ["jan"], ["silent"]])
        XCTAssertEqual(Set(current.groups.map(\.id)).count, 4)

        let joint = current.groups[0].accounts[0]
        XCTAssertEqual(joint.title, "Example Bank · Everyday …1234")
        XCTAssertEqual(joint.amount, .init(value: 4_900, currency: "PLN"))
        XCTAssertEqual(joint.held, .init(value: 100, currency: "PLN"))
        XCTAssertEqual(joint.fetchedAt, Date(timeIntervalSince1970: 1_798_030_000))
        XCTAssertFalse(joint.isStale)
        XCTAssertTrue(current.groups[1].accounts[0].isStale)
        XCTAssertNil(current.groups[1].accounts[0].held, "Nothing is blocked")
        let silent = current.groups[3].accounts[0]
        XCTAssertEqual(silent.title, "Other Bank")
        XCTAssertNil(silent.amount)
        XCTAssertNil(silent.fetchedAt)

        let cards = money.sections[1]
        let debt = BudgetMoney.Amount(value: try XCTUnwrap(Decimal(string: "321.09")), currency: "PLN")
        XCTAssertEqual(cards.totals, [debt])
        XCTAssertEqual(cards.groups.map(\.holder), [.person("Jan")])
        XCTAssertEqual(cards.groups[0].accounts[0].amount, debt, "What is owed, not what is available")
        XCTAssertTrue(cards.showsHolders)
        XCTAssertFalse(cards.showsSubtotal(of: cards.groups[0]))
        XCTAssertFalse(cards.isIncomplete)
        let accounts = money.sections.flatMap(\.groups).flatMap(\.accounts)
        XCTAssertEqual(accounts.filter(\.lacksLimit), [], "Only a card has a limit, and this one's is set")
    }

    func testACardWithoutALimitIsToldApartFromOneWithoutABalance() throws {
        let noDebt = Self.moneyJSON.replacingOccurrences(of: #""debt":"321.09""#, with: #""debt":null"#)
        for (json, lacksLimit) in [
            (noDebt, true), (noDebt.replacingOccurrences(of: #""available":"678.91""#, with: #""available":null"#), false),
        ] {
            let cards = try decodeMoney(json).sections[1]
            XCTAssertEqual(cards.kind, .creditCard)
            XCTAssertTrue(cards.isIncomplete)
            XCTAssertEqual(cards.totals, [], "A total of nothing would read as no debt")
            let card = cards.groups[0].accounts[0]
            XCTAssertNil(card.amount)
            XCTAssertEqual(card.lacksLimit, lacksLimit)
        }
    }

    func testMoneyWithoutHoldersIsOneGroupPerKind() throws {
        for holders in ["", #""holders":[],"#] {
            let money = try decodeMoney(#"""
            {"evaluated_at":1,"evaluation_date":"2026-12-23","period":"2026-12","income_window":null,\#(holders)
             "accounts":[
               {"account_id":"a","kind":"current","bank_name":"Example Bank","currency":"PLN","status":"available","available":"10.10"},
               {"account_id":"b","kind":"current","bank_name":"Other Bank","currency":"PLN","status":"available","available":"20.20"}],
             "totals":[{"currency":"PLN","status":"available","current":"30.30","savings":"0","other":"0","card_debt":"0",
                        "after_cards":"30.30","for_later":"0","left_now":null}]}
            """#)
            XCTAssertEqual(money.sections.count, 1)
            let section = try XCTUnwrap(money.sections.first)
            XCTAssertEqual(section.totals, [.init(value: Decimal(string: "30.30")!, currency: "PLN")])
            XCTAssertEqual(section.groups.map { $0.accounts.map(\.id) }, [["a", "b"]])
            XCTAssertFalse(section.showsHolders)
            XCTAssertFalse(section.showsSubtotal(of: section.groups[0]))
        }
    }

    func testMoneyKeepsKindsStatusesAndHoldersThatHestiaMayAdd() throws {
        let money = try decodeMoney(#"""
        {"evaluated_at":1,"evaluation_date":"2026-12-23","period":"2026-12","income_window":null,
         "accounts":[
           {"account_id":"a","kind":"pension","bank_name":"Example Bank","currency":"PLN","status":"frozen","available":"10",
            "holder":{"kind":"company","name":"Example Ltd"}},
           {"account_id":"b","kind":"other","bank_name":"Example Bank","currency":"PLN","status":"available","available":"5",
            "holder":{"kind":"trust","name":null}}],
         "holders":[],
         "totals":[{"currency":"PLN","status":"partial","current":"0","savings":"0","other":"15","card_debt":"0",
                    "after_cards":null,"for_later":"0","left_now":null}]}
        """#)
        XCTAssertEqual(money.sections.map(\.kind), [.other])
        XCTAssertEqual(money.sections[0].totals, [.init(value: 15, currency: "PLN")])
        XCTAssertEqual(money.sections[0].groups.map(\.holder), [.other("Example Ltd"), .other("trust")])
        XCTAssertEqual(money.sections[0].groups.map(\.totals), [[], []])
    }

    func testMoneyRejectsAnAmountThatIsNotANumber() {
        XCTAssertThrowsError(try decodeMoney(Self.moneyJSON.replacingOccurrences(of: #""4900""#, with: #""a lot""#)))
    }

    private func decodeMoney(_ json: String) throws -> BudgetMoney {
        try BudgetMoney(wire: JSONDecoder().decode(Components.Schemas.BudgetAnalyticsMoney.self, from: Data(json.utf8)))
    }

    func testCategoryRequiredParentIDRejectsMissingAndAcceptsExplicitNull() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.categoriesJSON.utf8)) as? [String: Any])
        var category = try XCTUnwrap((object["categories"] as? [[String: Any]])?.first)
        category.removeValue(forKey: "parent_id")
        object["categories"] = [category]

        XCTAssertThrowsError(try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsCategories.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )) { error in
            guard case DecodingError.keyNotFound(let key, _) = error else {
                return XCTFail("Expected keyNotFound, got \(error)")
            }
            XCTAssertEqual(key.stringValue, "parent_id")
        }

        category["parent_id"] = NSNull()
        object["categories"] = [category]
        let decoded = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsCategories.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(decoded.categories[0].parentId)
    }

    func testOverviewRequiredNullableKeysRejectMissingAndAcceptExplicitNull() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.overviewJSON.utf8)) as? [String: Any])
        let category = try XCTUnwrap((object["categories"] as? [[String: Any]])?.first)
        for requiredKey in ["category_id", "name"] {
            var missing = category
            missing.removeValue(forKey: requiredKey)
            object["categories"] = [missing]
            XCTAssertThrowsError(try JSONDecoder().decode(
                Components.Schemas.BudgetAnalyticsOverview.self,
                from: try JSONSerialization.data(withJSONObject: object)
            )) { error in
                guard case DecodingError.keyNotFound(let key, _) = error else {
                    return XCTFail("Expected keyNotFound, got \(error)")
                }
                XCTAssertEqual(key.stringValue, requiredKey)
            }
        }

        var explicitNulls = category
        explicitNulls["category_id"] = NSNull()
        explicitNulls["name"] = NSNull()
        object["categories"] = [explicitNulls]
        let decoded = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsOverview.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(decoded.categories[0].categoryId)
        XCTAssertNil(decoded.categories[0].name)
    }

    func testOverviewCategoryOneOffAbsentTrueFalseAndRejectsNull() throws {
        func decode(_ oneOff: Any?) throws -> Components.Schemas.BudgetAnalyticsOverview {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.overviewJSON.utf8)) as? [String: Any])
            var category = try XCTUnwrap((object["categories"] as? [[String: Any]])?.first)
            if let oneOff { category["one_off"] = oneOff } else { category.removeValue(forKey: "one_off") }
            object["categories"] = [category]
            return try JSONDecoder().decode(
                Components.Schemas.BudgetAnalyticsOverview.self,
                from: try JSONSerialization.data(withJSONObject: object)
            )
        }

        XCTAssertFalse(try decode(nil).categories[0].oneOff)
        XCTAssertTrue(try decode(true).categories[0].oneOff)
        XCTAssertFalse(try decode(false).categories[0].oneOff)
        XCTAssertThrowsError(try decode(NSNull()))
    }

    func testChartsRequiredSeriesRejectsMissingAndAcceptsExplicitNull() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.chartsJSON.utf8)) as? [String: Any])
        object.removeValue(forKey: "series")
        XCTAssertThrowsError(try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetCharts.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )) { error in
            guard case DecodingError.keyNotFound(let key, _) = error else {
                return XCTFail("Expected keyNotFound, got \(error)")
            }
            XCTAssertEqual(key.stringValue, "series")
        }

        object["series"] = NSNull()
        let decoded = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetCharts.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(decoded.series)
    }

    func testSeriesCategoryRequiredCategoryIDRejectsMissingAndAcceptsExplicitNull() throws {
        let explicitNull = Data(#"{"category_id":null,"net_spending":"1.00"}"#.utf8)
        let decoded = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetSeriesCategory.self,
            from: explicitNull
        )
        XCTAssertNil(decoded.categoryId)

        let missing = Data(#"{"net_spending":"1.00"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudgetSeriesCategory.self,
            from: missing
        )) { error in
            guard case DecodingError.keyNotFound(let key, _) = error else {
                return XCTFail("Expected keyNotFound, got \(error)")
            }
            XCTAssertEqual(key.stringValue, "category_id")
        }
    }

    func testSeriesCategoryOneOffAbsentTrueFalseAndRejectsNull() throws {
        func decode(_ oneOff: Any?) throws -> Components.Schemas.BudgetAnalyticsMonthlyBudgetSeriesCategory {
            var object: [String: Any] = [
                "category_id": NSNull(), "net_spending": "1.00", "one_off_key": NSNull(),
            ]
            if let oneOff { object["one_off"] = oneOff }
            return try JSONDecoder().decode(
                Components.Schemas.BudgetAnalyticsMonthlyBudgetSeriesCategory.self,
                from: try JSONSerialization.data(withJSONObject: object)
            )
        }

        let absent = try decode(nil)
        XCTAssertFalse(absent.oneOff)
        XCTAssertNil(absent.oneOffKey)
        XCTAssertTrue(try decode(true).oneOff)
        XCTAssertFalse(try decode(false).oneOff)
        XCTAssertThrowsError(try decode(NSNull()))
    }

    static let overviewJSON = #"""
    {
      "period":"2026-11","start":"2026-11-01","end":"2026-12-01","snapshot_digest":"digest",
      "scope":{"selected_accounts":1,"excluded_accounts":0,"uncertain_count":0,"unresolved_count":0,
        "import_unresolved_count":0,"freshness":[]},
      "currencies":[{
        "currency":"PLN","gross_debits":"600.123456789012345678","gross_credits":"2100.00",
        "expenses":"600.123456789012345678","income":"2000.00","refunds":"100.00",
        "unclassified_credit":"0","excluded_debits":"0","excluded_credits":"0",
        "transfer_debits":"0","transfer_credits":"0","net_spending":"500.123456789012345678"
      }],
      "months":[],
      "categories":[{
        "category_id":"groceries","name":"Groceries","archived":false,"currency":"PLN",
        "display_label":"Weekly food","display_name":null,"one_off":false,"one_off_key":null,
        "expenses":"600.123456789012345678","refunds":"100.00","net_spending":"500.123456789012345678"
      }],
      "transfer_summary":{"suggested":0,"accepted":0,"review":0,"rejected":0,"boundary":0,"scan_limited":false}
    }
    """#

    static let categoriesJSON = #"""
    {"categories":[{
      "id":"groceries","name":"Groceries","archived":false,"version":1,
      "created_at":100,"updated_at":200,"parent_id":null,"color_hue":120,
      "display_name":"Weekly food","translations":{"en":"Groceries","pl":"Spożywcze"}
    }]}
    """#

    static let chartsJSON = #"""
    {"budget":\#(monthlyJSON),"series":{
      "daily":[{"date":"2026-11-24","cumulative_spent":"500.123456789012345678"}],
      "months":[
        {"period":"2026-10","has_activity":true,"is_current_month":false,"income_estimate_partial":false,
         "provisional":false,"start_budget":"1800.00","spent":"400.00","categories":[]},
        {"period":"2026-11","has_activity":true,"is_current_month":true,"income_estimate_partial":false,
         "provisional":false,"start_budget":"2000.00","spent":"500.123456789012345678","categories":[]}
      ],
      "category_labels":[]
    }}
    """#

    static let monthlyJSON = #"""
    {
      "period":"2026-11","start":"2026-11-01","end":"2026-12-01",
      "cutoff":"2026-11-24","current_month":"2026-11","evaluated_at":1795557600,
      "evaluation_date":"2026-11-24","evaluation_timezone":"Europe/Warsaw",
      "currency":"PLN","available_currencies":["PLN","EUR"],
      "configuration":{"status":"ready","source":"saved","income_window":null},
      "coverage":{
        "ledger_as_of":null,"stale_selected_accounts":0,"purchase_date_fallback_count":0,
        "pending_transfer_rows":0,"transfer_scan_limited":false,"provisional":false,"has_activity":true
      },
      "summary":{"start_budget":"10000.123456789012345678","spent":"2345.67","remaining":"7654.45"},
      "expected_income":null,
      "pace":{
        "basis":"received","budget":"10000.123456789012345678","status":"runs_out",
        "daily_rate":null,"projected_month_spend":{"numerator":"4500.125","denominator":2},"exhaustion_day":26
      },
      "category_spend":[
        {
          "category_id":"groceries","name":"Groceries","display_label":null,"display_name":"Weekly food",
          "archived":false,"color_hue":null,"one_off":false,"one_off_key":null,
          "expenses":"1200.10","refunds":"0.00","net_spending":"1200.10",
          "limit":{
            "monthly_limit":"960.08","remaining":"-240.02","over_by":"240.02",
            "percent_used_floor":"125.9","warning_percent":80,"status":"exceeded"
          }
        },
        {
          "category_id":null,"name":null,"display_label":null,"display_name":null,
          "archived":false,"color_hue":null,"one_off":false,"one_off_key":null,
          "expenses":"1.01","refunds":"0","net_spending":"1.01","limit":null
        }
      ],
      "pass_through":null,
      "card_exposure":{"status":"unavailable","amount":null,"as_of_date":null},
      "card_debt":{"status":"partial","amount":"10.00","currency":"PLN","as_of_date":"2026-11-24"}
    }
    """#

    static let transactionsJSON = #"""
    {
      "period":"2026-11","start":"2026-11-01","end":"2026-12-01","snapshot_digest":"digest",
      "filtered_total":7,"next_cursor":"next-page",
      "transactions":[{
        "account_id":"acc","entry_reference":"tx-1","amount":"12.340000000000000001",
        "currency":"PLN","credit_debit_indicator":"DBIT","status":"BOOK",
        "booking_date":null,"value_date":"2026-11-20","transaction_date":null,
        "remittance_information":["Groceries","Card purchase"],"source":"api",
        "observed_at":100,"api_observed_at":null,"fingerprint":"fingerprint","transfer_fingerprint":"transfer",
        "annotation":{
          "version":1,"mode":"automatic","category_id":null,"kind":"purchase","stale":false,
          "label":null,"display_label":null
        },
        "effective":{"kind":"purchase","category_id":"groceries","source":"rule","rule_id":null},
        "metadata":{"creditor_name":"Shop","debtor_name":null,"mcc":null},
        "transfer":{"status":"none","decision_id":null,"candidate_count":0,"ambiguous":false}
      }]
    }
    """#

    static let statusJSON = #"""
    {
      "status":[{
        "connection":"bank","owner":"owner","enabled":true,"paused":false,
        "control_version":1,"selection_policy_version":1,"configured_accounts":1,"selected_accounts":1,
        "transactions":2,"unresolved":0,"uncertain_transactions":0,
        "offline_imports":0,"offline_transactions":0,"offline_unresolved":0,
        "last_attempt":null,"last_success":100,"next_attempt":200,"last_error":null,
        "failures":0,"valid_until":null,"renewal_due":false,
        "request_limits":{"next_attempt":200,"retry_at":null,"suspended":false},
        "accounts":[{
          "id":"acc","enabled":true,"configured":true,"paused":false,"control_version":1,"kind":"bank",
          "kind_confirmed_at":null,"last_attempt":null,"last_success":150,"last_error":null,
          "components":{
            "transactions":{
              "last_attempt":null,"last_success":300,"last_error":null,"failures":0,
              "next_attempt":400,"state":"ok","retry_at":null,"suspended":false,
              "stale":false,"age_seconds":null,"stale_after_seconds":600
            },
            "balances":{
              "last_attempt":null,"last_success":250,"last_error":null,"failures":0,
              "next_attempt":400,"state":"ok","retry_at":null,"suspended":false,
              "stale":false,"age_seconds":null,"stale_after_seconds":600
            }
          }
        }]
      }]
    }
    """#
}

extension BudgetMappingTests {
    /// The example of hestia #561, with an expected income, a person who is short and an account nobody is named for.
    static let forecastJSON = #"""
    {"status":"within_budget","budget":"8250","expected_income":"250","spent":"3250",
     "unsettled":{"amount":"120","complete":true},
     "fixed":{"amount":"1800","budget_amount":"600","items":[
       {"source":"recurring","schedule_id":null,"label":"Gym","amount":"300","budget_amount":"300",
        "expected_date":"2026-11-25","overdue":false,"approximate":false}]},
     "everyday":{"start":"2026-10-21","end":"2026-11-19","days":30,"spent":"3000","daily":"100","days_left":10,"expected":"1000"},
     "month_end":{"spent":"4970","remaining":"3280"},"runs_out_on":null,
     "days":[{"date":"2026-11-20","before":"3120","after":"3120"}],
     "savings":{"status":"available","left_now":"11000","still_to_pay":"2800","spare":"8200","holders":[
       {"holder":{"kind":"joint","name":null},"left_now":"4000","still_to_pay":"1800","spare":"2200"},
       {"holder":{"kind":"person","name":"Anna"},"left_now":"5000","still_to_pay":"500","spare":"4500"},
       {"holder":{"kind":"person","name":"Ben"},"left_now":"-1000","still_to_pay":"500","spare":"-1500"},
       {"holder":null,"left_now":null,"still_to_pay":"0","spare":null}]}}
    """#

    /// Two people, a joint account, a card and an account that nobody is named for. The name's case differs once.
    static let moneyJSON = #"""
    {
      "evaluated_at":1798030800,"evaluation_date":"2026-12-23","period":"2026-12","income_window":null,
      "accounts":[
        {"account_id":"ola","kind":"current","bank_name":"Example Bank","product":"Everyday","masked_suffix":"2222",
         "currency":"PLN","status":"stale","available":"3000.5","booked":"3000.5","held":"0.00","credit_limit":null,"debt":null,
         "for_later":"0","left_now":"3000.5","fetched_at":1797900000,"incomes":[],"holder":{"kind":"person","name":"Ola"}},
        {"account_id":"joint","kind":"current","bank_name":"Example Bank","product":"Everyday","masked_suffix":"1234",
         "currency":"PLN","status":"available","available":"4900","booked":"5000","held":"100","credit_limit":null,"debt":null,
         "for_later":"0","left_now":"4900","fetched_at":1798030000,"incomes":[],"holder":{"kind":"joint","name":null}},
        {"account_id":"jan","kind":"current","bank_name":"Other Bank","product":"","masked_suffix":"3333",
         "currency":"PLN","status":"available","available":"1000","booked":null,"held":null,"credit_limit":null,"debt":null,
         "for_later":null,"left_now":null,"fetched_at":1798030000,"incomes":[],"holder":{"kind":"person","name":"Jan"}},
        {"account_id":"ola-eur","kind":"current","bank_name":"Other Bank","product":null,"masked_suffix":"4444",
         "currency":"EUR","status":"available","available":"70","booked":"70","held":null,"credit_limit":null,"debt":null,
         "for_later":"0","left_now":"70","fetched_at":1798030000,"incomes":[],"holder":{"kind":"person","name":"ola"}},
        {"account_id":"silent","kind":"current","bank_name":"Other Bank","product":null,"masked_suffix":null,
         "currency":null,"status":"unavailable","available":null,"booked":null,"held":null,"credit_limit":null,"debt":null,
         "for_later":null,"left_now":null,"fetched_at":null,"incomes":[],"holder":null},
        {"account_id":"card","kind":"credit_card","bank_name":"Example Bank","product":"Card","masked_suffix":"9999",
         "currency":"PLN","status":"available","available":"678.91","booked":null,"held":null,"credit_limit":"1000",
         "debt":"321.09","for_later":null,"left_now":null,"fetched_at":1798030000,"incomes":[],
         "holder":{"kind":"person","name":"Jan"}},
        {"account_id":"savings","kind":"savings","bank_name":"Example Bank","product":null,"masked_suffix":"5555",
         "currency":"PLN","status":"available","available":"20000","booked":"20000","held":null,"credit_limit":null,"debt":null,
         "for_later":null,"left_now":null,"fetched_at":1798030000,"incomes":[],"holder":{"kind":"joint","name":null}},
        {"account_id":"unknown","kind":"unknown","bank_name":"Example Bank","product":null,"masked_suffix":"6666",
         "currency":"PLN","status":"available","available":"8","booked":"8","held":null,"credit_limit":null,"debt":null,
         "for_later":null,"left_now":null,"fetched_at":1798030000,"incomes":[],"holder":null}
      ],
      "totals":[
        {"currency":"PLN","status":"partial","current":"9000.5","savings":"20000","other":"8","card_debt":"321.09",
         "after_cards":null,"for_later":"0","left_now":null},
        {"currency":"EUR","status":"available","current":"70","savings":"0","other":"0","card_debt":"0",
         "after_cards":"70","for_later":"0","left_now":"70"}
      ],
      "holders":[
        {"holder":{"kind":"joint","name":null},"totals":[
          {"currency":"PLN","status":"available","current":"5000","savings":"20000","other":"0","card_debt":"0",
           "after_cards":"5000","for_later":"0","left_now":"5000"}]},
        {"holder":{"kind":"person","name":"Ola"},"totals":[
          {"currency":"PLN","status":"partial","current":"3000.5","savings":"0","other":"0","card_debt":"0",
           "after_cards":"3000.5","for_later":"0","left_now":null},
          {"currency":"EUR","status":"available","current":"70","savings":"0","other":"0","card_debt":"0",
           "after_cards":"70","for_later":"0","left_now":"70"}]},
        {"holder":{"kind":"person","name":"Jan"},"totals":[
          {"currency":"PLN","status":"available","current":"1000","savings":"0","other":"0","card_debt":"321.09",
           "after_cards":"678.91","for_later":"0","left_now":null}]},
        {"holder":null,"totals":[
          {"currency":"PLN","status":"partial","current":"0","savings":"0","other":"8","card_debt":"0",
           "after_cards":null,"for_later":"0","left_now":null}]}
      ]
    }
    """#
}

private actor MockBudgetAPI: BudgetAPI, ScopeBindingBudgetAPI {
    enum Call: Equatable {
        case monthly(String, String?)
        case transactions(String, String?, String?, String?, Int)
        case status
        case overview(String, String?)
        case categories
        case charts(String, String?, Int)
        case money
    }

    typealias MonthlyHandler = @Sendable (String, String?) async throws -> BudgetMonthly
    typealias TransactionsHandler = @Sendable (String, String?, String?, String?, Int) async throws -> BudgetTransactionPage
    typealias StatusHandler = @Sendable () async throws -> BudgetStatus
    typealias OverviewHandler = @Sendable (String, String?) async throws -> BudgetOverview
    typealias CategoriesHandler = @Sendable () async throws -> [BudgetCategoryDefinition]
    typealias ChartsHandler = @Sendable (String, String?, Int) async throws -> BudgetChartSeries?
    typealias MoneyHandler = @Sendable () async throws -> BudgetMoney?

    private let monthlyHandler: MonthlyHandler
    private let transactionsHandler: TransactionsHandler
    private let statusHandler: StatusHandler
    private let overviewHandler: OverviewHandler
    private let categoriesHandler: CategoriesHandler
    private let chartsHandler: ChartsHandler
    private let moneyHandler: MoneyHandler
    private(set) var calls: [Call] = []
    private(set) var boundScopes: [ReceiptSessionScope] = []

    init(
        monthly: @escaping MonthlyHandler = { period, currency in BudgetFixtures.monthly(period: period, currency: currency ?? "PLN") },
        transactions: @escaping TransactionsHandler = { _, _, _, _, _ in BudgetFixtures.page() },
        status: @escaping StatusHandler = { BudgetFixtures.status },
        overview: @escaping OverviewHandler = { period, currency in BudgetFixtures.overview(period: period, currency: currency ?? "PLN") },
        categories: @escaping CategoriesHandler = { BudgetFixtures.categoryCatalog },
        charts: @escaping ChartsHandler = { _, _, _ in BudgetFixtures.chartSeries },
        money: @escaping MoneyHandler = { nil }
    ) {
        monthlyHandler = monthly
        transactionsHandler = transactions
        statusHandler = status
        overviewHandler = overview
        categoriesHandler = categories
        chartsHandler = charts
        moneyHandler = money
    }

    func bindBudgetScope(_ scope: ReceiptSessionScope) -> any BudgetAPI {
        boundScopes.append(scope)
        return self
    }

    func monthlyBudget(period: String, currency: String?) async throws -> BudgetMonthly {
        calls.append(.monthly(period, currency))
        return try await monthlyHandler(period, currency)
    }

    func transactions(period: String, currency: String?, categoryID: String?, cursor: String?, limit: Int) async throws -> BudgetTransactionPage {
        calls.append(.transactions(period, currency, categoryID, cursor, limit))
        return try await transactionsHandler(period, currency, categoryID, cursor, limit)
    }

    func status() async throws -> BudgetStatus {
        calls.append(.status)
        return try await statusHandler()
    }

    func overview(period: String, currency: String?) async throws -> BudgetOverview {
        calls.append(.overview(period, currency))
        return try await overviewHandler(period, currency)
    }

    func categories() async throws -> [BudgetCategoryDefinition] {
        calls.append(.categories)
        return try await categoriesHandler()
    }

    func charts(period: String, currency: String?, history: Int) async throws -> BudgetChartSeries? {
        calls.append(.charts(period, currency, history))
        return try await chartsHandler(period, currency, history)
    }

    func money() async throws -> BudgetMoney? {
        calls.append(.money)
        return try await moneyHandler()
    }
}

private actor BudgetResponseGate {
    private var waiting = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiting }
    var isReleased: Bool { released }

    func wait() async {
        await withCheckedContinuation { continuation in
            if released { continuation.resume() }
            else {
                waiting = true
                self.continuation = continuation
            }
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class GatedBudgetTransport: ClientTransport, @unchecked Sendable {
    private let gate: BudgetResponseGate
    private let captured: CapturingTransport

    init(gate: BudgetResponseGate, status: Int = 200, body: String) {
        self.gate = gate
        captured = CapturingTransport(status: status, body: body)
    }

    var last: (request: HTTPRequest, body: Data)? { captured.last }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        await gate.wait()
        return try await captured.send(request, body: body, baseURL: baseURL, operationID: operationID)
    }
}

@MainActor
final class BudgetStoreTests: XCTestCase {
    private var now: Date { Date(timeIntervalSince1970: 1_795_557_600) }

    private func store(_ api: any BudgetAPI, now: Date? = nil) -> BudgetStore {
        BudgetStore(api: api, now: now ?? self.now)
    }

    func testLoadedPublishesOverviewTransactionsAndFreshness() async throws {
        let transaction = BudgetFixtures.transaction("one")
        let mock = MockBudgetAPI(transactions: { _, _, _, _, _ in BudgetFixtures.page([transaction]) })
        let store = store(mock)
        XCTAssertEqual(store.period, "2026-11")

        await store.load()

        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.overview, BudgetFixtures.monthly())
        XCTAssertEqual(store.analyticsOverview, BudgetFixtures.overview())
        XCTAssertEqual(store.categoryCatalog, BudgetFixtures.categoryCatalog)
        XCTAssertEqual(store.chartSeries, BudgetFixtures.chartSeries)
        XCTAssertEqual(store.transactions, [transaction])
        XCTAssertEqual(store.currency, "PLN")
        XCTAssertEqual(store.availableCurrencies, ["PLN", "EUR"])
        XCTAssertEqual(store.dataAsOf, BudgetFixtures.monthly().ledgerAsOf)
        let calls = await mock.calls
        XCTAssertTrue(calls.contains(.monthly("2026-11", nil)))
        XCTAssertTrue(calls.contains(.transactions("2026-11", "PLN", nil, nil, 50)))
        XCTAssertTrue(calls.contains(.overview("2026-11", "PLN")))
        XCTAssertTrue(calls.contains(.categories))
        XCTAssertTrue(calls.contains(.charts("2026-11", "PLN", 6)))
        XCTAssertFalse(calls.contains(.status))
    }

    func testDataAsOfUsesCoverageLedgerAsOfInsteadOfStatusSync() async {
        let expectedAsOf = Date(timeIntervalSince1970: 1_795_500_123)
        let mock = MockBudgetAPI(
            monthly: { period, currency in
                BudgetFixtures.monthly(period: period, currency: currency ?? "PLN", ledgerAsOf: expectedAsOf)
            },
            status: {
                XCTFail("BudgetStore must read dataAsOf from monthly coverage.ledger_as_of, not /status")
                return BudgetStatus(dataAsOf: Date(timeIntervalSince1970: 1))
            }
        )
        let store = store(mock)
        await store.load()

        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.dataAsOf, expectedAsOf)

        let nilAsOfMock = MockBudgetAPI(
            monthly: { period, currency in
                BudgetFixtures.monthly(period: period, currency: currency ?? "PLN", ledgerAsOf: nil)
            },
            status: { BudgetStatus(dataAsOf: Date(timeIntervalSince1970: 999)) }
        )
        let nilStore = self.store(nilAsOfMock)
        await nilStore.load()
        XCTAssertNil(nilStore.dataAsOf)
    }

    func testForbiddenAndUnavailableStates() async {
        let forbidden = store(MockBudgetAPI(monthly: { _, _ in throw BudgetError.forbidden }))
        await forbidden.load()
        XCTAssertEqual(forbidden.state, .forbidden)
        XCTAssertEqual(forbidden.failure, .forbidden)

        let unavailable = store(MockBudgetAPI(transactions: { _, _, _, _, _ in throw BudgetError.unavailable }))
        await unavailable.load()
        XCTAssertEqual(unavailable.state, .unavailable)
        XCTAssertEqual(unavailable.failure, .unavailable)
    }

    func testStaleResponseIsIgnored() async throws {
        let gate = BudgetResponseGate()
        let mock = MockBudgetAPI(monthly: { period, _ in
            if period == "2026-11" { await gate.wait() }
            return BudgetFixtures.monthly(period: period)
        }, transactions: { period, _, _, _, _ in
            BudgetFixtures.page([BudgetFixtures.transaction(period)])
        })
        let store = store(mock)
        let oldLoad = Task { await store.load() }
        try await waitUntil("the held monthly response") { await gate.isWaiting }

        await store.previousMonth()
        XCTAssertEqual(store.overview?.period, "2026-10")
        await gate.release()
        await oldLoad.value

        XCTAssertEqual(store.period, "2026-10")
        XCTAssertEqual(store.overview?.period, "2026-10")
        XCTAssertEqual(store.transactions.map(\.entryReference), ["2026-10"])
    }

    func testClearAfterTransactionsPreventsNativeAnalyticsFanout() async {
        @MainActor final class Clearer {
            var store: BudgetStore?
        }
        let clearer = Clearer()
        let mock = MockBudgetAPI(transactions: { _, _, _, _, _ in
            await clearer.store?.clear()
            return BudgetFixtures.page()
        })
        let store = store(mock)
        clearer.store = store

        await store.load()

        XCTAssertTrue(store.isCleared)
        let calls = await mock.calls
        XCTAssertTrue(calls.contains(.monthly("2026-11", nil)))
        XCTAssertTrue(calls.contains(.transactions("2026-11", "PLN", nil, nil, 50)))
        XCTAssertFalse(calls.contains(.overview("2026-11", "PLN")))
        XCTAssertFalse(calls.contains(.categories))
        XCTAssertFalse(calls.contains(.charts("2026-11", "PLN", 6)))
    }

    func testBalancesAreShownForTheCurrentMonthOnly() async {
        let mock = MockBudgetAPI(money: { BudgetFixtures.money })
        let store = store(mock)

        await store.load()
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))

        await store.previousMonth()
        XCTAssertEqual(store.period, "2026-10")
        XCTAssertEqual(store.balances, .hidden)
        let calls = await mock.calls
        XCTAssertEqual(calls.filter { $0 == .money }.count, 1, "An earlier month doesn't ask for them")

        await store.nextMonth()
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))
    }

    func testMissingBalancesLeaveTheRestOfTheBudget() async {
        let answers: [(MockBudgetAPI.MoneyHandler, BudgetStore.Balances)] = [
            ({ nil }, .hidden),
            ({ BudgetMoney(sections: []) }, .hidden),
            ({ throw BudgetError.unavailable }, .failed),
        ]
        for (money, expected) in answers {
            let store = store(MockBudgetAPI(money: money))
            await store.load()
            XCTAssertEqual(store.balances, expected)
            XCTAssertEqual(store.state, .loaded)
            XCTAssertEqual(store.overview, BudgetFixtures.monthly())
            XCTAssertNil(store.failure)
        }
    }

    func testBalancesThatArriveAfterAMonthChangeAreDropped() async throws {
        let gate = BudgetResponseGate()
        let store = store(MockBudgetAPI(money: {
            await gate.wait()
            return BudgetFixtures.money
        }))
        let load = Task { await store.load() }
        try await waitUntil("the balances") { await gate.isWaiting }

        await store.previousMonth()
        await gate.release()
        await load.value

        XCTAssertEqual(store.period, "2026-10")
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.balances, .hidden)
    }

    func testARefreshThatIsGivenUpKeepsTheBalances() async throws {
        let first = BudgetResponseGate()
        let gate = BudgetResponseGate()
        let store = store(MockBudgetAPI(money: {
            guard await first.isReleased else {
                await first.release()
                return BudgetFixtures.money
            }
            await gate.wait()
            try Task.checkCancellation()
            return nil
        }))
        await store.load()

        let refresh = Task { await store.refresh() }
        try await waitUntil("the balances of the refresh") { await gate.isWaiting }
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money), "Shown until there are new ones")
        refresh.cancel()
        await gate.release()
        await refresh.value

        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))
        XCTAssertEqual(store.state, .loaded)
        XCTAssertFalse(store.isRefreshing)
    }

    func testClearDropsTheBalances() async {
        let store = store(MockBudgetAPI(money: { BudgetFixtures.money }))
        await store.load()
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))
        store.clear()
        XCTAssertEqual(store.balances, .hidden)
    }

    func testNonKeepContentReloadClearsNativeAnalyticsWhileHeld() async throws {
        let gate = BudgetResponseGate()
        let mock = MockBudgetAPI(monthly: { period, currency in
            if period == "2026-10" { await gate.wait() }
            return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
        }, money: { BudgetFixtures.money })
        let store = store(mock)
        await store.load()
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))
        XCTAssertNotNil(store.analyticsOverview)
        XCTAssertFalse(store.categoryCatalog.isEmpty)
        XCTAssertNotNil(store.chartSeries)

        let reload = Task { await store.previousMonth() }
        try await waitUntil("the non-keepContent monthly reload") { await gate.isWaiting }
        XCTAssertEqual(store.balances, .hidden)
        XCTAssertNil(store.overview)
        XCTAssertNil(store.analyticsOverview)
        XCTAssertTrue(store.categoryCatalog.isEmpty)
        XCTAssertNil(store.chartSeries)

        await gate.release()
        await reload.value
        XCTAssertEqual(store.period, "2026-10")
        XCTAssertEqual(store.analyticsOverview?.period, "2026-10")
        XCTAssertFalse(store.categoryCatalog.isEmpty)
        XCTAssertNotNil(store.chartSeries)
    }

    func testBalancesShowLoadingWhileMoneyIsHeld() async throws {
        let gate = BudgetResponseGate()
        let store = store(MockBudgetAPI(money: {
            await gate.wait()
            return BudgetFixtures.money
        }))
        let load = Task { await store.load() }
        try await waitUntil("the balances request") { await gate.isWaiting }
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.balances, .loading)

        await gate.release()
        await load.value
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))
    }

    func testNativeCardFailuresIsolateAndRetryIndependently() async {
        actor Flag {
            var value = true
            func set(_ next: Bool) { value = next }
        }
        let failOverview = Flag()
        let failCategories = Flag()
        let failCharts = Flag()
        let mock = MockBudgetAPI(
            overview: { period, currency in
                if await failOverview.value { throw BudgetError.failed }
                return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
            },
            categories: {
                if await failCategories.value { throw BudgetError.unavailable }
                return BudgetFixtures.categoryCatalog
            },
            charts: { _, _, _ in
                if await failCharts.value { throw BudgetError.failed }
                return BudgetFixtures.chartSeries
            },
            money: { BudgetFixtures.money }
        )
        let store = store(mock)
        await store.load()

        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.overview, BudgetFixtures.monthly())
        XCTAssertEqual(store.balances, .loaded(BudgetFixtures.money))
        XCTAssertEqual(store.overviewState, .failed(.failed))
        XCTAssertEqual(store.categoriesState, .failed(.unavailable))
        XCTAssertEqual(store.chartsState, .failed(.failed))
        XCTAssertNil(store.analyticsOverview)
        XCTAssertTrue(store.categoryCatalog.isEmpty)
        XCTAssertNil(store.chartSeries)

        await failOverview.set(false)
        await store.retryOverview()
        XCTAssertEqual(store.overviewState, .loaded(BudgetFixtures.overview()))
        XCTAssertEqual(store.categoriesState, .failed(.unavailable))
        XCTAssertEqual(store.chartsState, .failed(.failed))

        await failCategories.set(false)
        await store.retryCategories()
        XCTAssertEqual(store.categoriesState, .loaded(BudgetFixtures.categoryCatalog))
        XCTAssertEqual(store.chartsState, .failed(.failed))

        await failCharts.set(false)
        await store.retryCharts()
        XCTAssertEqual(store.chartsState, .loaded(BudgetFixtures.chartSeries))
    }

    func testCardRetryIgnoresStaleResponseAfterMonthChange() async throws {
        actor Counter {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        let overviewAttempts = Counter()
        let gate = BudgetResponseGate()
        let mock = MockBudgetAPI(overview: { period, currency in
            if period == "2026-11" {
                if await overviewAttempts.next() == 1 { throw BudgetError.failed }
                await gate.wait()
            }
            return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
        })
        let store = store(mock)
        await store.load()
        XCTAssertEqual(store.overviewState, .failed(.failed))

        let retry = Task { await store.retryOverview() }
        try await waitUntil("the overview retry") { await gate.isWaiting }
        await store.previousMonth()
        await gate.release()
        await retry.value

        XCTAssertEqual(store.period, "2026-10")
        XCTAssertEqual(store.analyticsOverview?.period, "2026-10")
    }

    func testCancelledCardLoadOffersRetryInsteadOfEndlessLoading() async {
        actor Flag {
            var value = true
            func clear() { value = false }
        }
        let cancelled = Flag()
        let store = store(MockBudgetAPI(
            overview: { period, currency in
                if await cancelled.value { throw URLError(.cancelled) }
                return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
            },
            categories: {
                if await cancelled.value { throw CancellationError() }
                return BudgetFixtures.categoryCatalog
            },
            charts: { _, _, _ in
                if await cancelled.value { throw CancellationError() }
                return BudgetFixtures.chartSeries
            },
            money: {
                if await cancelled.value { throw CancellationError() }
                return BudgetFixtures.money
            }
        ))
        await store.load()

        XCTAssertEqual(store.state, .loaded)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.overviewState, .failed(.failed))
        XCTAssertEqual(store.categoriesState, .failed(.failed))
        XCTAssertEqual(store.chartsState, .failed(.failed))
        XCTAssertEqual(store.balances, .failed)

        // A cancelled retry can be tried again too.
        await store.retryOverview()
        await store.retryCategories()
        await store.retryCharts()
        XCTAssertEqual(store.overviewState, .failed(.failed))
        XCTAssertEqual(store.categoriesState, .failed(.failed))
        XCTAssertEqual(store.chartsState, .failed(.failed))

        await cancelled.clear()
        await store.retryOverview()
        await store.retryCategories()
        await store.retryCharts()
        XCTAssertEqual(store.overviewState, .loaded(BudgetFixtures.overview()))
        XCTAssertEqual(store.categoriesState, .loaded(BudgetFixtures.categoryCatalog))
        XCTAssertEqual(store.chartsState, .loaded(BudgetFixtures.chartSeries))
    }

    func testRefreshCancelledOverLoadingCardsKeepsTheirRetriesUsable() async throws {
        actor Counter {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        let months = Counter()
        let overviews = Counter()
        let gate = BudgetResponseGate()
        let store = store(MockBudgetAPI(
            monthly: { period, currency in
                if await months.next() == 2 { throw CancellationError() }
                return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
            },
            overview: { period, currency in
                if await overviews.next() == 1 { await gate.wait() }
                return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
            }
        ))
        let load = Task { await store.load() }
        try await waitUntil("the overview request") { await gate.isWaiting }
        XCTAssertEqual(store.overviewState, .loading)

        await store.refresh()
        await gate.release()
        await load.value
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.overviewState, .failed(.failed))
        XCTAssertEqual(store.categoriesState, .failed(.failed))
        XCTAssertEqual(store.chartsState, .failed(.failed))

        await store.retryOverview()
        XCTAssertEqual(store.overviewState, .loaded(BudgetFixtures.overview()))
    }

    func testCardRetryWaitsForARunningRefresh() async throws {
        actor Counter {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        let overviews = Counter()
        let gate = BudgetResponseGate()
        let store = store(MockBudgetAPI(overview: { period, currency in
            switch await overviews.next() {
            case 1: throw BudgetError.failed
            case 2: await gate.wait()
            default: break
            }
            return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
        }))
        await store.load()
        XCTAssertEqual(store.overviewState, .failed(.failed))

        let refresh = Task { await store.refresh() }
        try await waitUntil("the refreshed overview") { await gate.isWaiting }
        await store.retryOverview()
        let requests = await overviews.value
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(store.overviewState, .failed(.failed))

        await gate.release()
        await refresh.value
        XCTAssertEqual(store.overviewState, .loaded(BudgetFixtures.overview()))
    }

    func testCardRetryFinishesWhileMoreTransactionsLoad() async throws {
        actor Counter {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        let overviews = Counter()
        let gate = BudgetResponseGate()
        let store = store(MockBudgetAPI(
            transactions: { _, _, _, cursor, _ in
                cursor == nil
                    ? BudgetFixtures.page([BudgetFixtures.transaction("first")], nextCursor: "next", total: 2)
                    : BudgetFixtures.page([BudgetFixtures.transaction("second")], total: 2)
            },
            overview: { period, currency in
                if await overviews.next() == 1 { throw BudgetError.failed }
                await gate.wait()
                return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
            }
        ))
        await store.load()
        XCTAssertEqual(store.overviewState, .failed(.failed))

        let retry = Task { await store.retryOverview() }
        try await waitUntil("the overview retry") { await gate.isWaiting }
        await store.loadMore()
        XCTAssertEqual(store.transactions.map(\.entryReference), ["first", "second"])
        await gate.release()
        await retry.value
        XCTAssertEqual(store.overviewState, .loaded(BudgetFixtures.overview()))
    }

    func testCardRetryAndInitialNativeAuthDenialPublishDenialState() async {
        actor ErrorBox {
            var value: BudgetError = .failed
            func set(_ next: BudgetError) { value = next }
        }
        let overviewError = ErrorBox()
        let store1 = store(MockBudgetAPI(overview: { _, _ in throw await overviewError.value }))
        await store1.load()
        XCTAssertEqual(store1.state, .loaded)
        await overviewError.set(.unauthorized)
        await store1.retryOverview()
        XCTAssertEqual(store1.state, .unauthorized)
        XCTAssertNil(store1.overview)

        let categoriesError = ErrorBox()
        let store2 = store(MockBudgetAPI(categories: { throw await categoriesError.value }))
        await store2.load()
        XCTAssertEqual(store2.state, .loaded)
        await categoriesError.set(.forbidden)
        await store2.retryCategories()
        XCTAssertEqual(store2.state, .forbidden)

        let chartsError = ErrorBox()
        let store3 = store(MockBudgetAPI(charts: { _, _, _ in throw await chartsError.value }))
        await store3.load()
        XCTAssertEqual(store3.state, .loaded)
        await chartsError.set(.unauthorized)
        await store3.retryCharts()
        XCTAssertEqual(store3.state, .unauthorized)

        let store4 = store(MockBudgetAPI(categories: { throw BudgetError.forbidden }))
        await store4.load()
        XCTAssertEqual(store4.state, .forbidden)
    }

    func testPeriodNavigationDoesNotEnterFutureMonth() async {
        let mock = MockBudgetAPI()
        let store = store(mock)
        await store.load()

        await store.previousMonth()
        XCTAssertEqual(store.period, "2026-10")
        await store.nextMonth()
        XCTAssertEqual(store.period, "2026-11")
        let before = await mock.calls.count
        await store.nextMonth()
        let after = await mock.calls.count
        XCTAssertEqual(after, before)
    }

    func testCurrencyChangeReloadsBothAnalyticsRequests() async {
        let mock = MockBudgetAPI()
        let store = store(mock)
        await store.load()

        await store.selectCurrency("EUR")

        XCTAssertEqual(store.currency, "EUR")
        let calls = await mock.calls
        XCTAssertTrue(calls.contains(.monthly("2026-11", "EUR")))
        XCTAssertTrue(calls.contains(.transactions("2026-11", "EUR", nil, nil, 50)))
    }

    func testPagingAppendsWithoutDuplicates() async {
        let one = BudgetFixtures.transaction("one")
        let two = BudgetFixtures.transaction("two")
        let three = BudgetFixtures.transaction("three")
        let mock = MockBudgetAPI(transactions: { _, _, _, cursor, _ in
            if cursor == nil { return BudgetFixtures.page([one, two], nextCursor: "page-2", total: 3) }
            return BudgetFixtures.page([two, three], total: 3)
        })
        let store = store(mock)
        await store.load()

        await store.loadMore()

        XCTAssertEqual(store.transactions, [one, two, three])
        XCTAssertNil(store.nextCursor)
        XCTAssertEqual(store.filteredTotal, 3)
        let calls = await mock.calls
        XCTAssertTrue(calls.contains(.transactions("2026-11", "PLN", nil, "page-2", 50)))
    }

    func testCategoryFilterIsPassedThroughAndClears() async {
        let mock = MockBudgetAPI()
        let store = store(mock)
        await store.load()

        await store.selectCategory("groceries")
        var calls = await mock.calls
        XCTAssertTrue(calls.contains(.transactions("2026-11", "PLN", "groceries", nil, 50)))
        XCTAssertEqual(store.categoryID, "groceries")

        await store.selectCategory(nil)
        calls = await mock.calls
        XCTAssertTrue(calls.contains(.transactions("2026-11", "PLN", nil, nil, 50)))
        XCTAssertNil(store.categoryID)
    }

    func testClearDropsContentAndIgnoresInflightResponse() async throws {
        let gate = BudgetResponseGate()
        let mock = MockBudgetAPI(monthly: { period, currency in
            await gate.wait()
            return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
        }, transactions: { _, _, _, _, _ in
            BudgetFixtures.page([BudgetFixtures.transaction("sensitive")])
        })
        let store = store(mock)
        let load = Task { await store.load() }
        try await waitUntil("the held clear response") { await gate.isWaiting }

        store.clear()
        await gate.release()
        await load.value

        XCTAssertNil(store.overview)
        XCTAssertNil(store.analyticsOverview)
        XCTAssertTrue(store.categoryCatalog.isEmpty)
        XCTAssertNil(store.chartSeries)
        XCTAssertTrue(store.transactions.isEmpty)
        XCTAssertNil(store.dataAsOf)
        XCTAssertTrue(store.availableCurrencies.isEmpty)
    }

    func testFirstTransactionsAndCursorPagesSendResolvedAndIdenticalFilters() async {
        let one = BudgetFixtures.transaction("one")
        let two = BudgetFixtures.transaction("two")
        let mock = MockBudgetAPI(
            monthly: { period, currency in
                BudgetFixtures.monthly(period: period, currency: currency ?? "EUR", availableCurrencies: ["EUR", "PLN"])
            },
            transactions: { _, _, category, cursor, _ in
                if category == "groceries", cursor == nil {
                    return BudgetFixtures.page([one], nextCursor: "page-2", total: 2)
                }
                if category == "groceries", cursor == "page-2" {
                    return BudgetFixtures.page([two], nextCursor: nil, total: 2)
                }
                return BudgetFixtures.page([one], nextCursor: "root-page-2", total: 2)
            }
        )
        let store = store(mock)

        await store.load()
        await store.selectCategory("groceries")
        await store.loadMore()

        let txCalls = await mock.calls.filter {
            if case .transactions = $0 { return true }
            return false
        }
        XCTAssertEqual(txCalls, [
            .transactions("2026-11", "EUR", nil, nil, 50),
            .transactions("2026-11", "EUR", "groceries", nil, 50),
            .transactions("2026-11", "EUR", "groceries", "page-2", 50),
        ])
    }

    func testClearDuringStaleCursorRestartPreventsNativeAnalyticsFanout() async {
        actor StaleStage {
            var sawStale = false
            func markStale() { sawStale = true }
        }
        @MainActor final class Clearer {
            var store: BudgetStore?
        }
        let stage = StaleStage()
        let clearer = Clearer()
        let mock = MockBudgetAPI(transactions: { _, _, _, cursor, _ in
            switch cursor {
            case nil:
                if await stage.sawStale {
                    await clearer.store?.clear()
                    return BudgetFixtures.page([BudgetFixtures.transaction("new")])
                }
                return BudgetFixtures.page([BudgetFixtures.transaction("old")], nextCursor: "stale", total: 2)
            case "stale":
                await stage.markStale()
                throw BudgetError.staleCursor
            default:
                return BudgetFixtures.page()
            }
        })
        let store = store(mock)
        clearer.store = store
        await store.load()

        await store.loadMore()

        XCTAssertTrue(store.isCleared)
        let calls = await mock.calls
        XCTAssertEqual(calls.filter { if case .overview = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(calls.filter { $0 == .categories }.count, 1)
        XCTAssertEqual(calls.filter { if case .charts = $0 { return true }; return false }.count, 1)
    }

    func testStaleCursor409RestartsPageSequenceAndKeepsLoadMoreActive() async {
        let oldOne = BudgetFixtures.transaction("old-1")
        let newOne = BudgetFixtures.transaction("new-1")
        let newTwo = BudgetFixtures.transaction("new-2")
        let newThree = BudgetFixtures.transaction("new-3")
        let initialAsOf = Date(timeIntervalSince1970: 1_795_557_000)
        let refreshedAsOf = Date(timeIntervalSince1970: 1_795_558_000)
        actor RestartState {
            var sawStale = false
            func markStale() { sawStale = true }
        }
        let state = RestartState()
        let restartMock = MockBudgetAPI(
            monthly: { period, currency in
                if await state.sawStale {
                    return BudgetFixtures.monthly(
                        period: period, currency: currency ?? "PLN",
                        ledgerAsOf: refreshedAsOf, spent: 750
                    )
                }
                return BudgetFixtures.monthly(
                    period: period, currency: currency ?? "PLN",
                    ledgerAsOf: initialAsOf, spent: 500
                )
            },
            transactions: { _, _, _, cursor, _ in
                switch cursor {
                case nil:
                    if await state.sawStale {
                        return BudgetFixtures.page([newOne, newTwo], nextCursor: "fresh-cursor-2", total: 3)
                    }
                    return BudgetFixtures.page([oldOne], nextCursor: "stale-cursor-1", total: 3)
                case "stale-cursor-1":
                    await state.markStale()
                    throw BudgetError.staleCursor
                case "fresh-cursor-2":
                    return BudgetFixtures.page([newThree], nextCursor: nil, total: 3)
                default:
                    XCTFail("Unexpected cursor \(String(describing: cursor))")
                    return BudgetFixtures.page()
                }
            },
            overview: { period, currency in
                BudgetFixtures.overview(
                    period: period, currency: currency ?? "PLN", spent: await state.sawStale ? 750 : 500
                )
            },
            categories: {
                let title = await state.sawStale ? "Fresh categories" : "Stale categories"
                return [BudgetCategoryDefinition(
                    id: "groceries", name: title, displayName: title, parentID: nil,
                    colorHue: nil, archived: false, translations: [:]
                )]
            },
            charts: { period, _, _ in
                let spent: Decimal = await state.sawStale ? 750 : 500
                return BudgetChartSeries(
                    daily: [], months: [BudgetChartMonth(period: period, startBudget: 2_000, spent: spent)]
                )
            }
        )
        let restartStore = store(restartMock)
        await restartStore.load()
        XCTAssertEqual(restartStore.overview?.summary?.spent, 500)
        XCTAssertEqual(restartStore.analyticsOverview?.currencies.first?.netSpending, 500)
        XCTAssertEqual(restartStore.categoryCatalog.first?.displayName, "Stale categories")
        XCTAssertEqual(restartStore.chartSeries?.months.first?.spent, 500)
        XCTAssertEqual(restartStore.dataAsOf, initialAsOf)
        XCTAssertEqual(restartStore.nextCursor, "stale-cursor-1")

        await restartStore.loadMore()

        XCTAssertEqual(restartStore.state, .loaded)
        XCTAssertFalse(restartStore.isLoadingMore)
        XCTAssertEqual(restartStore.overview?.summary?.spent, 750)
        XCTAssertEqual(restartStore.analyticsOverview?.currencies.first?.netSpending, 750)
        XCTAssertEqual(restartStore.categoryCatalog.first?.displayName, "Fresh categories")
        XCTAssertEqual(restartStore.chartSeries?.months.first?.spent, 750)
        XCTAssertEqual(restartStore.dataAsOf, refreshedAsOf)
        XCTAssertEqual(restartStore.transactions, [newOne, newTwo])
        XCTAssertEqual(restartStore.nextCursor, "fresh-cursor-2")
        XCTAssertEqual(restartStore.filteredTotal, 3)

        let monthlyCountAfterRecovery = await restartMock.calls.filter {
            if case .monthly = $0 { return true }
            return false
        }.count
        XCTAssertEqual(monthlyCountAfterRecovery, 2)

        await restartStore.loadMore()

        XCTAssertEqual(restartStore.state, .loaded)
        XCTAssertFalse(restartStore.isLoadingMore)
        XCTAssertEqual(restartStore.transactions, [newOne, newTwo, newThree])
        XCTAssertNil(restartStore.nextCursor)
    }

    func testOverlappingReloadDuringPaginationDropsOldCursorAndIsNeverCancelled() async throws {
        // 1. Currency change racing with queued loadMore()
        actor CancellationTracker {
            var reloadCancelled = false
            func markCancelled() { reloadCancelled = true }
        }
        let currencyTracker = CancellationTracker()
        let currencyGate = BudgetResponseGate()
        let currencyMock = MockBudgetAPI(
            monthly: { period, currency in
                if currency == "EUR" {
                    await currencyGate.wait()
                    if Task.isCancelled { await currencyTracker.markCancelled() }
                }
                return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
            },
            transactions: { _, currency, _, cursor, _ in
                if cursor == "old-cursor" {
                    XCTFail("Old cursor must never be sent after a reload reservation")
                }
                if currency == "EUR" {
                    return BudgetFixtures.page([BudgetFixtures.transaction("eur-tx")])
                }
                return BudgetFixtures.page([BudgetFixtures.transaction("pln-tx")], nextCursor: "old-cursor", total: 2)
            }
        )
        let currencyStore = store(currencyMock)
        await currencyStore.load()
        XCTAssertEqual(currencyStore.nextCursor, "old-cursor")

        let currencyReload = Task { await currencyStore.selectCurrency("EUR") }
        let queuedCurrencyLoadMore = Task { await currencyStore.loadMore() }
        try await waitUntil("held EUR monthly reload") { await currencyGate.isWaiting }
        // Even while suspended, a direct loadMore() must also see the reserved reload.
        await currencyStore.loadMore()
        await currencyGate.release()
        await currencyReload.value
        await queuedCurrencyLoadMore.value

        let currencyWasCancelled = await currencyTracker.reloadCancelled
        XCTAssertFalse(currencyWasCancelled)
        XCTAssertEqual(currencyStore.state, .loaded)
        XCTAssertEqual(currencyStore.currency, "EUR")
        XCTAssertEqual(currencyStore.transactions.map(\.entryReference), ["eur-tx"])
        let currencyCalls = await currencyMock.calls
        XCTAssertFalse(currencyCalls.contains(.transactions("2026-11", "PLN", nil, "old-cursor", 50)))

        // 2. Month change racing with queued loadMore()
        let monthTracker = CancellationTracker()
        let monthGate = BudgetResponseGate()
        let monthMock = MockBudgetAPI(
            monthly: { period, currency in
                if period == "2026-10" {
                    await monthGate.wait()
                    if Task.isCancelled { await monthTracker.markCancelled() }
                }
                return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
            },
            transactions: { period, _, _, cursor, _ in
                if cursor == "nov-cursor" {
                    XCTFail("Old cursor must never be sent after month navigation")
                }
                if period == "2026-10" {
                    return BudgetFixtures.page([BudgetFixtures.transaction("oct-tx")])
                }
                return BudgetFixtures.page([BudgetFixtures.transaction("nov-tx")], nextCursor: "nov-cursor", total: 2)
            }
        )
        let monthStore = store(monthMock)
        await monthStore.load()
        XCTAssertEqual(monthStore.nextCursor, "nov-cursor")

        let monthReload = Task { await monthStore.previousMonth() }
        let queuedMonthLoadMore = Task { await monthStore.loadMore() }
        try await waitUntil("held 2026-10 monthly reload") { await monthGate.isWaiting }
        await monthStore.loadMore()
        await monthGate.release()
        await monthReload.value
        await queuedMonthLoadMore.value

        let monthWasCancelled = await monthTracker.reloadCancelled
        XCTAssertFalse(monthWasCancelled)
        XCTAssertEqual(monthStore.state, .loaded)
        XCTAssertEqual(monthStore.period, "2026-10")
        XCTAssertEqual(monthStore.transactions.map(\.entryReference), ["oct-tx"])
    }

    func testDenial401And403ClearAllStoreDataAndCancelPendingWork() async throws {
        for denialError in [BudgetError.unauthorized, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken, .forbidden] {
            let expectedState: BudgetStore.State = denialError == .forbidden ? .forbidden : .unauthorized
            let mock = MockBudgetAPI(transactions: { _, _, _, cursor, _ in
                if cursor == nil {
                    return BudgetFixtures.page([BudgetFixtures.transaction("one")], nextCursor: "page-2", total: 2)
                }
                throw denialError
            })
            let store = store(mock)
            await store.load()
            await store.selectCategory("groceries")
            XCTAssertNotNil(store.overview)
            XCTAssertFalse(store.transactions.isEmpty)
            XCTAssertEqual(store.nextCursor, "page-2")
            XCTAssertEqual(store.categoryID, "groceries")

            // Denial on pagination must wipe all stored data and move into denial state.
            await store.loadMore()

            XCTAssertEqual(store.state, expectedState)
            XCTAssertTrue(store.isDenied)
            XCTAssertEqual(store.failure, denialError)
            XCTAssertNil(store.overview)
            XCTAssertTrue(store.transactions.isEmpty)
            XCTAssertEqual(store.filteredTotal, 0)
            XCTAssertNil(store.nextCursor)
            XCTAssertNil(store.dataAsOf)
            XCTAssertTrue(store.availableCurrencies.isEmpty)
            XCTAssertNil(store.currency)
            XCTAssertNil(store.categoryID)
            XCTAssertFalse(store.isLoadingMore)

            // Denial during refresh after overview was already populated must wipe all cached data too.
            actor RefreshStage {
                var failTransactions = false
                func arm() { failTransactions = true }
            }
            let stage = RefreshStage()
            let refreshMock = MockBudgetAPI(
                monthly: { period, _ in BudgetFixtures.monthly(period: period) },
                transactions: { _, _, _, _, _ in
                    if await stage.failTransactions { throw denialError }
                    return BudgetFixtures.page([BudgetFixtures.transaction("tx")], nextCursor: "c1", total: 2)
                }
            )
            let refreshStore = self.store(refreshMock)
            await refreshStore.load()
            XCTAssertNotNil(refreshStore.overview)
            XCTAssertEqual(refreshStore.transactions.count, 1)
            XCTAssertEqual(refreshStore.nextCursor, "c1")

            await stage.arm()
            await refreshStore.refresh()

            XCTAssertEqual(refreshStore.state, expectedState)
            XCTAssertTrue(refreshStore.isDenied)
            XCTAssertNil(refreshStore.overview)
            XCTAssertTrue(refreshStore.transactions.isEmpty)
            XCTAssertNil(refreshStore.nextCursor)
            XCTAssertNil(refreshStore.dataAsOf)
            XCTAssertTrue(refreshStore.availableCurrencies.isEmpty)
            XCTAssertNil(refreshStore.currency)
            XCTAssertNil(refreshStore.categoryID)
        }
    }

    func testDenialCancelsInFlightWork() async throws {
        for denialError in [BudgetError.unauthorized, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken, .forbidden] {
            actor CancelTracker {
                var wasCancelled = false
                func mark() { wasCancelled = true }
            }
            let tracker = CancelTracker()
            let gate = BudgetResponseGate()
            let mock = MockBudgetAPI(monthly: { period, _ in
                if period == "2026-11" {
                    await gate.wait()
                    if Task.isCancelled { await tracker.mark() }
                }
                if period == "2026-10" {
                    throw denialError
                }
                return BudgetFixtures.monthly(period: period)
            })
            let store = store(mock)
            let pending = Task { await store.load() }
            try await waitUntil("held load") { await gate.isWaiting }

            await store.previousMonth()
            await gate.release()
            await pending.value

            let cancelled = await tracker.wasCancelled
            XCTAssertTrue(cancelled)
            XCTAssertEqual(store.state, denialError == .forbidden ? .forbidden : .unauthorized)
            XCTAssertNil(store.overview)
            XCTAssertTrue(store.transactions.isEmpty)
            XCTAssertNil(store.nextCursor)
        }
    }

    func testClearIsTerminalSoQueuedViewActionsCannotRestartStore() async {
        let mock = MockBudgetAPI(transactions: { _, _, _, _, _ in
            BudgetFixtures.page([BudgetFixtures.transaction("one")], nextCursor: "page-2", total: 2)
        })
        let store = store(mock)
        await store.load()
        let countAtClear = await mock.calls.count

        store.clear()

        await store.load()
        await store.refresh()
        await store.previousMonth()
        await store.nextMonth()
        await store.selectCurrency("EUR")
        await store.selectCategory("groceries")
        await store.loadMore()

        let countAfter = await mock.calls.count
        XCTAssertEqual(countAfter, countAtClear)
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.overview)
        XCTAssertTrue(store.transactions.isEmpty)
        XCTAssertNil(store.nextCursor)
    }

    func testDenialIsTerminalSoQueuedLoadSendsNothingAndClosesSheet() async throws {
        for denialError in [BudgetError.unauthorized, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken, .forbidden] {
            let mock = MockBudgetAPI(monthly: { _, _ in throw denialError })
            let store = store(mock)

            await store.load()

            XCTAssertTrue(store.isDenied)
            let callsAfterDenial = await mock.calls.count

            // Every action (including a queued load()) must be a no-op after 401 or 403.
            await store.load()
            await store.refresh()
            await store.previousMonth()
            await store.nextMonth()
            await store.selectCurrency("EUR")
            await store.selectCategory("groceries")
            await store.loadMore()

            let callsAfterQueued = await mock.calls.count
            XCTAssertEqual(callsAfterQueued, callsAfterDenial)
            XCTAssertTrue(store.isDenied)

            // Route denial through BudgetView's close callback (onClose -> HomeView.closeBudget()).
            var closeCallbackCount = 0
            let view = BudgetView(store: store) { closeCallbackCount += 1 }
            XCTAssertTrue(view.closeIfDenied())
            XCTAssertEqual(closeCallbackCount, 1)

            // Also verify BudgetView hosted in a UIWindow triggers onClose automatically on denial.
            var hostedClosed = false
            let hostedStore = self.store(MockBudgetAPI(monthly: { _, _ in throw denialError }))
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
            let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let controller = UIHostingController(rootView: BudgetView(store: hostedStore) {
                hostedClosed = true
            })
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousKeyWindow?.makeKey()
            }
            // Hosting a SwiftUI view in a window waits on the run loop. Under coverage
            // instrumentation on CI that has taken ~20s, so allow more than the 5s default.
            try await waitUntil("BudgetView denial closes the sheet", timeout: .seconds(60)) { hostedClosed }
            XCTAssertTrue(hostedStore.isDenied)
            XCTAssertTrue(hostedClosed)
        }
    }

    func testSignOutUsesSamePathToClearBudgetStore() async throws {
        let mock = MockHestiaAPI()
        let app = AppState(
            api: mock,
            receiptPairing: ReceiptPairing(api: BudgetExchangeStub(), store: MemoryDeviceTokenStore(BudgetFixtures.device())),
            sessionStore: try testCredentialSessionStore(origin: BudgetFixtures.origin, token: "session-token"),
            events: { AsyncStream { $0.finish() } }
        )
        app.nativeBudgetEnabled = true
        await mock.setFeatures(BudgetFixtures.features)
        await mock.setCapabilities(BudgetFixtures.owner)
        await app.connect()

        let store = try XCTUnwrap(app.makeBudgetStore(now: now))
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertNotNil(store.overview)

        await app.signOut()

        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.overview)
        XCTAssertTrue(store.transactions.isEmpty)
        XCTAssertNil(store.nextCursor)
        await store.load()
        XCTAssertNil(store.overview)
    }

    func testTheMonthEndIsItsLastDay() async throws {
        let polish = Locale(identifier: "pl")
        for (today, last) in [
            ("2026-12-05", "31 gru"), ("2026-11-30", "30 lis"), ("2027-02-01", "28 lut"), ("2028-02-28", "29 lut"),
        ] {
            let store = store(MockBudgetAPI(), now: try XCTUnwrap(BudgetWire.day(today)))
            XCTAssertEqual(BudgetStore.dayTitle(for: store.monthEnd, locale: polish), last)
        }
        let store = store(MockBudgetAPI(monthly: { period, _ in BudgetFixtures.monthly(period: period) }))
        await store.load()
        await store.previousMonth()
        XCTAssertEqual(store.overview?.period, "2026-10")
        XCTAssertEqual(BudgetStore.dayTitle(for: store.monthEnd, locale: polish), "31 paź")
    }

    func testPeriodAndNavigationWithTimezoneEastOfWarsaw() async throws {
        let previousTZ = TimeZone.ReferenceType.default
        TimeZone.ReferenceType.default = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        defer { TimeZone.ReferenceType.default = previousTZ }

        // 2026-11-30 22:30 UTC is 2026-11-30 23:30 in Europe/Warsaw, but 2026-12-01 07:30 in Asia/Tokyo.
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T22:30:00Z"))
        XCTAssertEqual(Calendar.current.component(.month, from: instant), 12)

        let mock = MockBudgetAPI()
        let store = BudgetStore(api: mock, now: instant)
        XCTAssertEqual(store.period, "2026-11")
        XCTAssertFalse(store.canGoNext)

        await store.load()
        await store.nextMonth()
        let callsAfterBlockedNext = await mock.calls
        XCTAssertEqual(store.period, "2026-11")
        XCTAssertEqual(callsAfterBlockedNext.filter { if case .monthly = $0 { return true }; return false }.count, 1)

        await store.previousMonth()
        XCTAssertEqual(store.period, "2026-10")
        XCTAssertTrue(store.canGoNext)

        await store.nextMonth()
        XCTAssertEqual(store.period, "2026-11")
        XCTAssertFalse(store.canGoNext)
    }

    func testPeriodAndNavigationWithBuddhistDeviceCalendarAndServerCurrentMonth() async throws {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Bangkok"))
        // Year 2569 in Buddhist calendar == 2026 Gregorian.
        let janDate = try XCTUnwrap(buddhist.date(from: DateComponents(year: 2569, month: 1, day: 15, hour: 12)))

        let mock = MockBudgetAPI(monthly: { period, currency in
            BudgetFixtures.monthly(period: period, currentMonth: "2026-01", currency: currency ?? "PLN")
        })
        let store = BudgetStore(api: mock, now: janDate)
        XCTAssertEqual(store.period, "2026-01")
        XCTAssertFalse(store.canGoNext)

        // Month title must always format the Warsaw Gregorian month regardless of Buddhist locale or west timezone.
        let previousTZ = TimeZone.ReferenceType.default
        TimeZone.ReferenceType.default = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        defer { TimeZone.ReferenceType.default = previousTZ }
        let title = BudgetStore.monthTitle(for: store.monthDate, locale: Locale(identifier: "en_US@calendar=buddhist"))
        XCTAssertEqual(title, "January 2026")

        await store.load()
        await store.previousMonth()
        XCTAssertEqual(store.period, "2025-12")
        XCTAssertTrue(store.canGoNext)

        await store.nextMonth()
        XCTAssertEqual(store.period, "2026-01")
        XCTAssertFalse(store.canGoNext)

        // Server's current_month caps forward navigation even when device clock is ahead.
        let serverAheadOrBehindMock = MockBudgetAPI(monthly: { period, currency in
            BudgetFixtures.monthly(period: period, currentMonth: "2026-10", currency: currency ?? "PLN")
        })
        let cappedStore = BudgetStore(api: serverAheadOrBehindMock, now: now)
        await cappedStore.previousMonth()
        XCTAssertEqual(cappedStore.period, "2026-10")
        XCTAssertEqual(cappedStore.serverCurrentMonth, "2026-10")
        XCTAssertFalse(cappedStore.canGoNext)
        let beforeBlocked = await serverAheadOrBehindMock.calls.count
        await cappedStore.nextMonth()
        let afterBlocked = await serverAheadOrBehindMock.calls.count
        XCTAssertEqual(afterBlocked, beforeBlocked)
    }
}

@MainActor
final class BudgetSavingsCardTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_798_000_000)
    private let people: [BudgetForecast.Savings.Share] = [
        .init(holder: .joint, leftNow: 100, stillToPay: 50, spare: 50),
        .init(holder: .person("Ben"), leftNow: -1_000, stillToPay: 500, spare: -1_500),
        .init(holder: nil, leftNow: nil, stillToPay: 0, spare: nil),
    ]

    func testOnlyMissingMoneyIsRed() throws {
        XCTAssertFalse(try hasRed(savings(forecast: 200, spare: 200, lowest: 200, shares: people)))
        XCTAssertFalse(try hasRed(savings(forecast: -300, spare: 0, lowest: 0)))
        XCTAssertFalse(try hasRed(savings(forecast: -300, spare: -300, shares: people)), "An older answer")
        XCTAssertFalse(try hasRed(savings(leftNow: nil, forecast: nil, spare: nil)))

        XCTAssertTrue(try hasRed(savings(forecast: -500, spare: -100, lowest: -100)))
        XCTAssertFalse(try hasRed(savings(forecast: -500, spare: -100, lowest: -100, isMinor: true)))
        XCTAssertTrue(try hasRed(savings(leftNow: -25, forecast: -25, spare: -25)))
    }

    func testTheWarningNamesItsDayAndWhatIsMissing() throws {
        let english = Locale(identifier: "en_US")
        let november22 = try Date("2026-11-22T00:00:00+01:00", strategy: .iso8601)
        func sentence(_ amount: Decimal) -> String {
            var message = BudgetForecast.Savings.Advice.shortfall(amount, on: november22, isMinor: false)
                .message(currency: "USD", locale: english)
            message.locale = english
            return String(localized: message)
        }
        XCTAssertEqual(sentence(100), "On Nov 22 you may be $100.00 short even if you stay within budget.")
        for tiny in ["0.004", "0.00001"] {
            let amount = try XCTUnwrap(Decimal(string: tiny, locale: Locale(identifier: "en_US_POSIX")))
            XCTAssertEqual(sentence(amount), "On Nov 22 you may be $\(tiny) short even if you stay within budget.", "Never zero")
        }
    }

    func testWhatItAddsUpToIsClosedAtFirst() {
        let withPeople = savings(forecast: 200, spare: 200, shares: people)
        let withoutPeople = savings(forecast: 200, spare: 200)
        XCTAssertEqual(height(of: card(withPeople)), height(of: card(withoutPeople)))
        XCTAssertGreaterThan(
            height(of: card(withPeople).disclosureGroupStyle(OpenStyle())),
            height(of: card(withoutPeople).disclosureGroupStyle(OpenStyle()))
        )
    }

    private func savings(
        leftNow: Decimal? = 500, forecast: Decimal?, spare: Decimal?, lowest: Decimal? = nil, isMinor: Bool = false,
        shares: [BudgetForecast.Savings.Share] = []
    ) -> BudgetForecast.Savings {
        BudgetForecast.Savings(
            leftNow: leftNow, stillToPay: 800, forecast: forecast, spare: spare,
            outlook: lowest.map {
                .init(lowest: $0, lowestOn: day, expectedIncome: 450, rentCover: 200, everydaySpending: 400, isMinor: isMinor)
            },
            isIncomplete: leftNow == nil, shares: shares
        )
    }

    private func card(_ savings: BudgetForecast.Savings) -> some View {
        BudgetSavingsCard(savings: savings, currency: "PLN", monthEnd: day).frame(width: 390).tint(Theme.accentText)
    }

    private func height(of view: some View) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 390, height: CGFloat.infinity)).height
    }

    /// Looks at every pixel of the card with its details open.
    private func hasRed(_ savings: BudgetForecast.Savings) throws -> Bool {
        let renderer = ImageRenderer(content: card(savings).disclosureGroupStyle(OpenStyle()))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 0, to: pixels.count, by: 4).contains {
            pixels[$0] > 220 && pixels[$0 + 1] < 90 && pixels[$0 + 2] < 90
        }
    }

    /// What the details look like after a tap.
    private struct OpenStyle: DisclosureGroupStyle {
        func makeBody(configuration: DisclosureGroupStyleConfiguration) -> some View {
            VStack {
                configuration.label
                configuration.content
            }
        }
    }
}

@MainActor
final class BudgetClientTests: XCTestCase {
    private func pairedClient(
        _ transport: any ClientTransport,
        onCredentialLookup: @escaping () -> Void = {},
        budgetEnabled: @escaping @Sendable () -> Bool = { true }
    ) throws -> APIClient {
        let sessionStore = try testCredentialSessionStore(origin: BudgetFixtures.origin, token: "session-token")
        return APIClient(
            transport: transport,
            receiptPairing: BudgetFixtures.paired(sessionStore, onLoad: onCredentialLookup),
            sessionStore: sessionStore,
            budgetEnabled: budgetEnabled
        )
    }

    func testMonthlyWireRequestHasPathQueryAndDeviceBearer() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.monthlyJSON)
        let api = try pairedClient(transport)

        _ = try await api.monthlyBudget(period: "2026-11", currency: "EUR")

        let request = try XCTUnwrap(transport.last?.request)
        let components = try XCTUnwrap(URLComponents(string: request.path ?? ""))
        XCTAssertEqual(components.path, "/api/budget/analytics/monthly-budget")
        XCTAssertEqual(query(components)["period"], "2026-11")
        XCTAssertEqual(query(components)["currency"], "EUR")
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(request.headerFields[.cookie])
    }

    func testTransactionsWireRequestHasFiltersCursorAndLimit() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.transactionsJSON)
        let api = try pairedClient(transport)

        let page = try await api.transactions(
            period: "2026-10", currency: "PLN", categoryID: "uncategorised",
            cursor: "cursor value", limit: 50
        )

        let request = try XCTUnwrap(transport.last?.request)
        let components = try XCTUnwrap(URLComponents(string: request.path ?? ""))
        XCTAssertEqual(components.path, "/api/budget/analytics/transactions")
        let items = query(components)
        XCTAssertEqual(items["period"], "2026-10")
        XCTAssertEqual(items["currency"], "PLN")
        XCTAssertEqual(items["category_id"], "uncategorised")
        XCTAssertEqual(items["cursor"], "cursor value")
        XCTAssertEqual(items["limit"], "50")
        XCTAssertNil(items["kind"])
        XCTAssertNil(items["query"])
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        let contractHeader = HTTPField.Name("X-Hestia-Contract-Version")!
        XCTAssertEqual(request.headerFields.filter { $0.name == contractHeader }.map(\.value), ["0.60.0"])
        XCTAssertEqual(page.transactions.first?.payee, "Shop")
        XCTAssertNil(page.transactions.first?.receipt)
    }

    func testTransactionsWireResponseDecodesNegotiatedReceipt() async throws {
        let response = try BudgetMappingTests.transactionsData(receipt: BudgetMappingTests.transactionReceiptObject())
        let api = try pairedClient(StubTransport { request in
            XCTAssertEqual(request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.60.0")
            return (200, response)
        })
        let page = try await api.transactions(period: "2026-11", currency: nil, categoryID: nil, cursor: nil, limit: 50)
        XCTAssertEqual(page.transactions.first?.receipt?.shopName, "Test issuer")
    }

    func testTransactionsPreservePageWhenOneReceiptIsMalformed() async throws {
        let confirmed = BudgetMappingTests.transactionReceiptObject()
        var malformed = confirmed
        malformed.removeValue(forKey: "shop_name")
        let needsReview = BudgetMappingTests.transactionReceiptObject(status: "needs_review")
        let response = try BudgetMappingTests.transactionsData(rows: [
            ["entry_reference": "tx-1", "receipt": confirmed],
            ["entry_reference": "tx-2", "receipt": malformed],
            ["entry_reference": "tx-3", "receipt": needsReview],
        ])
        let api = try pairedClient(StubTransport { _ in (200, response) })
        let page = try await api.transactions(period: "2026-11", currency: nil, categoryID: nil, cursor: nil, limit: 50)

        XCTAssertEqual(page.transactions.map(\.entryReference), ["tx-1", "tx-2", "tx-3"])
        XCTAssertEqual(page.transactions.map { $0.receipt?.status }, [.confirmed, nil, .needsReview])
        XCTAssertEqual(page.nextCursor, "next-page")
        XCTAssertEqual(page.filteredTotal, 7)
    }

    func testStatusWireRequestAndErrorMapping() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.statusJSON)
        let api = try pairedClient(transport)
        _ = try await api.status()
        XCTAssertEqual(transport.last?.request.path, "/api/budget/status")
        XCTAssertEqual(transport.last?.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")

        XCTAssertEqual(BudgetError.from(status: 401), .unauthorized)
        XCTAssertEqual(BudgetError.from(status: 403), .forbidden)
        XCTAssertEqual(BudgetError.from(status: 404), .unavailable)
        XCTAssertEqual(BudgetError.from(status: 503), .unavailable)
        XCTAssertEqual(BudgetError.from(status: 500), .failed)
    }

    func testOverviewWireRequestHasPeriodCurrencyAndDeviceBearer() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.overviewJSON)
        let api = try pairedClient(transport)

        let overview = try await api.overview(period: "2026-11", currency: "EUR")

        XCTAssertEqual(overview.period, "2026-11")
        let request = try XCTUnwrap(transport.last?.request)
        let components = try XCTUnwrap(URLComponents(string: request.path ?? ""))
        XCTAssertEqual(components.path, "/api/budget/analytics/overview")
        XCTAssertEqual(query(components)["period"], "2026-11")
        XCTAssertEqual(query(components)["currency"], "EUR")
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(request.headerFields[.cookie])
    }

    func testCategoriesWireRequestUsesOnlyDeviceBearer() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.categoriesJSON)
        let api = try pairedClient(transport)

        let categories = try await api.categories()

        XCTAssertEqual(categories.map(\.id), ["groceries"])
        XCTAssertEqual(transport.last?.request.path, "/api/budget/analytics/categories")
        XCTAssertEqual(transport.last?.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(transport.last?.request.headerFields[.cookie])
    }

    func testChartsWireRequestHasHistoryAndDeviceBearer() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.chartsJSON)
        let api = try pairedClient(transport)

        let charts = try await api.charts(period: "2026-11", currency: "PLN", history: 12)

        XCTAssertEqual(charts?.months.count, 2)
        let request = try XCTUnwrap(transport.last?.request)
        let components = try XCTUnwrap(URLComponents(string: request.path ?? ""))
        XCTAssertEqual(components.path, "/api/budget/analytics/monthly-budget/charts")
        XCTAssertEqual(query(components)["period"], "2026-11")
        XCTAssertEqual(query(components)["currency"], "PLN")
        XCTAssertEqual(query(components)["history"], "12")
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(request.headerFields[.cookie])
    }

    func testMonthWireRequestAsksForTheForecast() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.monthlyJSON)
        _ = try await pairedClient(transport).monthlyBudget(period: "2026-11", currency: "PLN")
        XCTAssertEqual(transport.last?.request.headerFields[contractVersionHeader], "0.142.0")
    }

    func testAnOlderHestiaIsAskedForTheMonthWithoutAForecast() async throws {
        let versions = OSAllocatedUnfairLock(initialState: [String?]())
        let api = try pairedClient(StubTransport { request in
            let version = request.headerFields[contractVersionHeader]
            versions.withLock { $0.append(version) }
            guard version == nil else {
                return (400, Data(#"{"ok":false,"error":"budget_analytics_contract_version_invalid"}"#.utf8))
            }
            return (200, Data(BudgetMappingTests.monthlyJSON.utf8))
        })

        let monthly = try await api.monthlyBudget(period: "2026-11", currency: "PLN")

        XCTAssertEqual(monthly.forecast, .notOffered)
        XCTAssertEqual(monthly.pace?.status, .runsOut)
        XCTAssertEqual(versions.withLock { $0 }, ["0.142.0", "0.141.0", "0.111.0", nil])
    }

    func testAHestiaIsAskedForTheNewestVersionThatItKnows() async throws {
        let refusal = #"{"ok":false,"error":"budget_analytics_contract_version_invalid"}"#
        for (refused, known) in [(["0.142.0"], "0.141.0"), (["0.142.0", "0.141.0"], "0.111.0")] {
            for (status, body) in [(200, BudgetMappingTests.monthlyJSON), (503, ""), (403, refusal)] {
                let versions = OSAllocatedUnfairLock(initialState: [String?]())
                let api = try pairedClient(StubTransport { request in
                    let version = request.headerFields[contractVersionHeader]
                    versions.withLock { $0.append(version) }
                    if let version, refused.contains(version) { return (400, Data(refusal.utf8)) }
                    return (status, Data(body.utf8))
                })

                let monthly = try? await api.monthlyBudget(period: "2026-11", currency: "PLN")

                XCTAssertEqual(monthly?.period, status == 200 ? "2026-11" : nil)
                XCTAssertEqual(versions.withLock { $0 }, refused + [known], "Nothing more, also after another error")
            }
        }
    }

    func testAHestiaThatRefusesEveryRequestIsAnError() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let api = try pairedClient(StubTransport { _ in
            count.withLock { $0 += 1 }
            return (400, Data(#"{"ok":false,"error":"budget_analytics_contract_version_invalid"}"#.utf8))
        })
        do {
            _ = try await api.monthlyBudget(period: "2026-11", currency: "PLN")
            XCTFail("Expected no answer")
        } catch {
            XCTAssertNotNil(error as? BudgetError)
            XCTAssertEqual(count.withLock { $0 }, 4)
        }
    }

    func testABudgetTurnedOffMeanwhileIsNotAskedForAgain() async throws {
        let isOn = OSAllocatedUnfairLock(initialState: true)
        let versions = OSAllocatedUnfairLock(initialState: [String?]())
        let api = try pairedClient(StubTransport { request in
            versions.withLock { $0.append(request.headerFields[contractVersionHeader]) }
            isOn.withLock { $0 = false }
            return (400, Data(#"{"ok":false,"error":"budget_analytics_contract_version_invalid"}"#.utf8))
        }, budgetEnabled: { isOn.withLock { $0 } })
        do {
            _ = try await api.monthlyBudget(period: "2026-11", currency: "PLN")
            XCTFail("Expected no answer")
        } catch {
            XCTAssertEqual(versions.withLock { $0 }, ["0.142.0"])
        }
    }

    func testABudgetTurnedOffDuringTheCredentialLookupIsNotAskedForAgain() async throws {
        let isOn = OSAllocatedUnfairLock(initialState: true)
        let versions = OSAllocatedUnfairLock(initialState: [String?]())
        let api = try pairedClient(StubTransport { request in
            versions.withLock { $0.append(request.headerFields[contractVersionHeader]) }
            return (400, Data(#"{"ok":false,"error":"budget_analytics_contract_version_invalid"}"#.utf8))
        }, onCredentialLookup: {
            if versions.withLock({ !$0.isEmpty }) { isOn.withLock { $0 = false } }
        }, budgetEnabled: { isOn.withLock { $0 } })
        do {
            _ = try await api.monthlyBudget(period: "2026-11", currency: "PLN")
            XCTFail("Expected no answer")
        } catch {
            XCTAssertEqual(versions.withLock { $0 }, ["0.142.0"])
        }
    }

    func testOnlyARefusedVersionIsAskedAgain() async throws {
        for (status, body) in [
            (400, #"{"ok":false,"error":"budget_analytics_invalid_period"}"#), (403, #"{"ok":false,"error":"budget_forbidden"}"#),
            (403, #"{"ok":false,"error":"budget_analytics_contract_version_invalid"}"#),
            (401, #"{"ok":false,"error":"device_token_revoked"}"#), (503, ""),
        ] {
            let versions = OSAllocatedUnfairLock(initialState: [String?]())
            let api = try pairedClient(StubTransport { request in
                versions.withLock { $0.append(request.headerFields[contractVersionHeader]) }
                return (status, Data(body.utf8))
            })
            do {
                _ = try await api.monthlyBudget(period: "2026-11", currency: "PLN")
                XCTFail("Expected \(status)")
            } catch {
                XCTAssertNotNil(error as? BudgetError, "\(status)")
            }
            XCTAssertEqual(versions.withLock { $0 }, ["0.142.0"], "\(status)")
        }
    }

    func testMoneyWireRequestAsksForHoldersWithTheDeviceBearer() async throws {
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.moneyJSON)
        let api = try pairedClient(transport)

        let money = try await api.money()

        XCTAssertEqual(money?.sections.count, 4)
        let request = try XCTUnwrap(transport.last?.request)
        XCTAssertEqual(request.path, "/api/budget/analytics/money")
        XCTAssertEqual(request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], "0.110.0")
        XCTAssertEqual(request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(request.headerFields[.cookie])
    }

    /// Before 0.109.0 hestia refuses the unknown route like a lost permission. That must not close the budget.
    func testMoneyFromAnOlderHestiaIsNotADenial() async throws {
        for (status, body) in [(403, #"{"ok":false,"error":"budget_forbidden"}"#), (403, ""), (404, #"{"error":"not_found"}"#)] {
            let (money, denials) = try await boundMoney(status: status, body: body)
            XCTAssertNil(try money.get(), "\(status) \(body)")
            XCTAssertEqual(denials, [], "\(status) \(body)")
        }
    }

    func testAnEndedTokenIsStillADenialForMoney() async throws {
        let (money, denials) = try await boundMoney(status: 401, body: #"{"ok":false,"error":"device_token_revoked"}"#)
        XCTAssertThrowsError(try money.get()) { XCTAssertEqual($0 as? BudgetError, .revokedDeviceToken) }
        XCTAssertEqual(denials, [.revokedDeviceToken])
    }

    func testMoneyThatFailsForAnotherReasonIsAnError() async throws {
        for status in [400, 429, 500, 503] {
            let (money, denials) = try await boundMoney(status: status, body: #"{"ok":false,"error":"failed"}"#)
            XCTAssertThrowsError(try money.get(), "\(status)")
            XCTAssertEqual(denials, [], "\(status)")
        }
    }

    private func boundMoney(status: Int, body: String) async throws -> (Result<BudgetMoney?, any Error>, [BudgetError]) {
        var denials: [BudgetError] = []
        let scope = ReceiptSessionScope(
            origin: BudgetFixtures.origin, actor: "u", ownerKey: BudgetFixtures.ownerKey, credential: fakeDeviceToken
        )
        let api = SessionBoundBudgetAPI(
            api: try pairedClient(CapturingTransport(status: status, body: body)), scope: scope, isCurrent: { true },
            onDenial: { denials.append($0); return true }
        )
        do {
            return (.success(try await api.money()), denials)
        } catch {
            return (.failure(error), denials)
        }
    }

    func testBudgetClientRethrowsCancellationErrors() async throws {
        for kind in ["CancellationError", "URLError.cancelled"] {
            let api = try pairedClient(StubTransport { _ in
                if kind == "CancellationError" { throw CancellationError() }
                throw URLError(.cancelled)
            })
            do {
                _ = try await api.overview(period: "2026-11", currency: "PLN")
                XCTFail("Expected cancellation for \(kind)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(kind) became \(error)")
                XCTAssertNil(error as? BudgetError)
            }
        }
    }

    func testBudgetClientDiscardsLateResponseWhenBoundSessionChanges() async throws {
        let gate = BudgetResponseGate()
        let transport = GatedBudgetTransport(gate: gate, body: BudgetMappingTests.overviewJSON)
        let sessionStore = try testCredentialSessionStore(origin: BudgetFixtures.origin, token: "session-token")
        let pairing = BudgetFixtures.paired(sessionStore)
        let api = APIClient(
            transport: transport, receiptPairing: pairing, sessionStore: sessionStore, budgetEnabled: { true }
        )
        let request = Task { try await api.overview(period: "2026-11", currency: "PLN") }
        try await waitUntil("the scope-bound budget response") { await gate.isWaiting }

        let replacement = try sessionStore.commitAuthoritative(
            origin: BudgetFixtures.origin, actor: "other", token: "v2.other.session"
        )
        await gate.release()
        do {
            _ = try await request.value
            XCTFail("Expected the late response to be discarded")
        } catch is CancellationError {}

        XCTAssertEqual(sessionStore.currentSnapshot(), replacement)
        XCTAssertEqual(transport.last?.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(transport.last?.request.headerFields[.cookie])
    }

    func testBudgetClientDiscardsLateDenialWhenBoundSessionChanges() async throws {
        let gate = BudgetResponseGate()
        let transport = GatedBudgetTransport(
            gate: gate, status: 403, body: #"{"ok":false,"error":"budget_forbidden"}"#
        )
        let sessionStore = try testCredentialSessionStore(origin: BudgetFixtures.origin, token: "session-token")
        let api = APIClient(
            transport: transport, receiptPairing: BudgetFixtures.paired(sessionStore),
            sessionStore: sessionStore, budgetEnabled: { true }
        )
        let request = Task { try await api.overview(period: "2026-11", currency: "PLN") }
        try await waitUntil("the scope-bound budget denial") { await gate.isWaiting }

        let replacement = try sessionStore.commitAuthoritative(
            origin: BudgetFixtures.origin, actor: "other", token: "v2.other.session"
        )
        await gate.release()
        do {
            _ = try await request.value
            XCTFail("Expected the late denial to be discarded")
        } catch is CancellationError {}
        XCTAssertEqual(sessionStore.currentSnapshot(), replacement)
    }

    func testSessionBoundBudgetAPIForwardsAdmittedScopeToAPIClient() async throws {
        let scope = ReceiptSessionScope(
            origin: BudgetFixtures.origin, actor: "u", ownerKey: BudgetFixtures.ownerKey, credential: fakeDeviceToken
        )
        let mock = MockBudgetAPI()
        let boundMock = SessionBoundBudgetAPI(api: mock, scope: scope, isCurrent: { true }, onDenial: { _ in true })
        _ = try await boundMock.status()
        let forwardedScopes = await mock.boundScopes
        XCTAssertEqual(forwardedScopes, [scope])

        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.statusJSON)
        let client = try pairedClient(transport)
        let boundClient = SessionBoundBudgetAPI(api: client, scope: scope, isCurrent: { true }, onDenial: { _ in true })
        _ = try await boundClient.status()
        XCTAssertEqual(transport.last?.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(transport.last?.request.headerFields[.cookie])
    }

    func testForbiddenResponseWithEmptyBodyIsMapped() async throws {
        let api = try pairedClient(StubTransport { _ in (403, nil) })
        do {
            _ = try await api.monthlyBudget(period: "2026-11", currency: nil)
            XCTFail("Expected forbidden")
        } catch {
            XCTAssertEqual(error as? BudgetError, .forbidden)
        }
    }

    func testStaleCursor409WireResponseMapsToStaleCursor() async throws {
        let api = try pairedClient(StubTransport { _ in
            (409, Data(#"{"ok":false,"error":"budget_analytics_stale_cursor"}"#.utf8))
        })
        do {
            _ = try await api.transactions(
                period: "2026-11", currency: "PLN", categoryID: nil, cursor: "c1", limit: 50
            )
            XCTFail("Expected staleCursor")
        } catch {
            XCTAssertEqual(error as? BudgetError, .staleCursor)
        }
    }

    func testDispatchGateBlocksAllBudgetMethodsByDefaultAndWhenDisabled() async throws {
        let store = MemoryDeviceTokenStore(.init(server: AppConfig.serverURL, credential: fakeDeviceToken))
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.monthlyJSON)
        // The build flag is on. This fixture still has no eligible budget credential.
        let defaultClient = APIClient(
            transport: transport,
            receiptPairing: ReceiptPairing(store: store),
            sessionStore: try testCredentialSessionStore(token: "session-token")
        )
        let disabledClient = try pairedClient(transport, budgetEnabled: { false })

        for api in [defaultClient, disabledClient] {
            do {
                _ = try await api.monthlyBudget(period: "2026-11", currency: "PLN")
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            do {
                _ = try await api.transactions(period: "2026-11", currency: "PLN", categoryID: nil, cursor: nil, limit: 50)
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            do {
                _ = try await api.status()
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            do {
                _ = try await api.overview(period: "2026-11", currency: "PLN")
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            do {
                _ = try await api.categories()
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            do {
                _ = try await api.charts(period: "2026-11", currency: "PLN", history: 6)
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            do {
                _ = try await api.money()
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(error as? BudgetError, .forbidden)
            }
            XCTAssertNil(transport.last)
        }

        final class GateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var enabled = false
            func set(_ value: Bool) { lock.withLock { enabled = value } }
            func get() -> Bool { lock.withLock { enabled } }
        }
        let gate = GateBox()
        let dynamicClient = try pairedClient(transport, budgetEnabled: { gate.get() })
        gate.set(true)
        _ = try await dynamicClient.monthlyBudget(period: "2026-11", currency: "PLN")
        XCTAssertNotNil(transport.last)

        let transportAfter = CapturingTransport(status: 200, body: BudgetMappingTests.monthlyJSON)
        let gatedAgain = try pairedClient(transportAfter, budgetEnabled: { gate.get() })
        gate.set(false)
        do {
            _ = try await gatedAgain.status()
            XCTFail("Expected forbidden")
        } catch {
            XCTAssertEqual(error as? BudgetError, .forbidden)
        }
        XCTAssertNil(transportAfter.last)
    }

    func testDispatchGateBlocksDirectGeneratedClientBudgetCallsWhenDisabled() async throws {
        let store = MemoryDeviceTokenStore(.init(server: AppConfig.serverURL, credential: fakeDeviceToken))
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.monthlyJSON)
        // The build flag is on. Calling the generated client still blocks without an eligible credential.
        let defaultClient = APIClient(
            transport: transport,
            receiptPairing: ReceiptPairing(store: store),
            sessionStore: try testCredentialSessionStore(token: "session-token")
        )

        let directCalls: [@Sendable () async throws -> Void] = [
            { _ = try await defaultClient.requestClient().getBudgetAnalyticsMonthlyBudget(.init()) },
            { _ = try await defaultClient.requestClient().getBudgetAnalyticsTransactions(.init(query: .init(period: "2026-11"))) },
            { _ = try await defaultClient.requestClient().getBudgetStatus(.init()) },
            { _ = try await defaultClient.requestClient().getBudgetAnalyticsOverview(.init(query: .init(period: "2026-11"))) },
            { _ = try await defaultClient.requestClient().getBudgetAnalyticsCategories(.init()) },
            { _ = try await defaultClient.requestClient().getBudgetAnalyticsMonthlyBudgetCharts(.init()) },
            { _ = try await defaultClient.requestClient().getBudgetAnalyticsMoney(.init()) },
        ]
        for call in directCalls {
            do {
                try await call()
                XCTFail("Expected forbidden")
            } catch {
                XCTAssertEqual(BudgetError.wrap(error), .forbidden)
                let clientError = try XCTUnwrap(error as? ClientError)
                XCTAssertEqual(clientError.underlyingError as? BudgetError, .forbidden)
            }
            XCTAssertNil(transport.last)
        }
    }

    func testBudget401And403DoNotTouchReceiptPairingOrSession() async throws {
        let permissions = Permission.deviceEligibleIDs
        let deviceStore = MemoryDeviceTokenStore(BudgetFixtures.device(permissions: permissions.sorted { $0.rawValue < $1.rawValue }))
        let pairing = ReceiptPairing(store: deviceStore)
        let sessionStore = try testCredentialSessionStore(origin: BudgetFixtures.origin, token: "session-token")
        let originalSession = sessionStore.currentSnapshot()

        let mockHestia = MockHestiaAPI()
        await mockHestia.setFeatures(BudgetFixtures.features)
        await mockHestia.setCapabilities(.init(user: "u", ownBudget: .init(
            permissions: permissions, canView: true, canUseReceipts: true, canManageDevices: true
        )))
        await mockHestia.setDiscovery(.init(
            devices: .init(additionalProperties: [:]),
            globals: .init(cribTemp: 21, outdoorHumidity: 50, outdoorTemp: 10),
            irButtons: [],
            klima: .init(file: "k.ir", powerOn: .init(additionalProperties: ["cool": [18, 19, 20]]), presets: ["off"]),
            klimaState: .init(mode: "cool", power: false, temp: 20),
            mode: "standalone",
            ruleVocab: .init(cmpOps: [], conditionTypes: [], frameActionOps: [], modes: [],
                             presenceEvents: [], stateFields: .init(), sunEvents: [], triggerTypes: []),
            summary: .init(confirmed: 0, total: 0, unknown: 0),
            targetMode: "standalone"
        ))
        let app = AppState(
            api: mockHestia,
            receiptPairing: pairing,
            sessionStore: sessionStore,
            events: { _ in AsyncStream { $0.finish() } }
        )
        await app.connect()
        XCTAssertEqual(app.phase, .ready)
        XCTAssertEqual(pairing.status, .paired)

        for (status, body) in [
            (401, #"{"error":{"code":"device_token_expired"}}"#),
            (403, #"{"ok":false,"error":"budget_forbidden"}"#),
        ] {
            let api = APIClient(
                transport: CapturingTransport(status: status, body: body),
                receiptPairing: pairing,
                sessionStore: sessionStore,
                budgetEnabled: { true }
            )
            let expected: BudgetError = status == 401 ? .expiredDeviceToken : .forbidden
            let calls: [@Sendable () async throws -> Void] = [
                { _ = try await api.monthlyBudget(period: "2026-11", currency: nil) },
                { _ = try await api.transactions(period: "2026-11", currency: "PLN", categoryID: nil, cursor: nil, limit: 50) },
                { _ = try await api.status() },
                { _ = try await api.overview(period: "2026-11", currency: "PLN") },
                { _ = try await api.categories() },
                { _ = try await api.charts(period: "2026-11", currency: "PLN", history: 6) },
            ]
            for call in calls {
                do {
                    try await call()
                    XCTFail("Expected \(expected)")
                } catch {
                    XCTAssertEqual(error as? BudgetError, expected)
                }
            }
            XCTAssertEqual(pairing.status, .paired)
            XCTAssertEqual(deviceStore.load()?.credential, fakeDeviceToken)
            XCTAssertEqual(sessionStore.currentSnapshot(), originalSession)
            XCTAssertEqual(app.phase, .ready)
            XCTAssertEqual(app.whoami?.user, "u")
        }
    }

    private func query(_ components: URLComponents) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
    }
}

extension MockHestiaAPI: BudgetAPI {
    func monthlyBudget(period: String, currency: String?) async throws -> BudgetMonthly {
        if let budgetStub { return try await budgetStub.monthlyBudget(period: period, currency: currency) }
        return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
    }

    func transactions(period: String, currency: String?, categoryID: String?, cursor: String?, limit: Int) async throws -> BudgetTransactionPage {
        if let budgetStub {
            return try await budgetStub.transactions(
                period: period, currency: currency, categoryID: categoryID, cursor: cursor, limit: limit
            )
        }
        return BudgetFixtures.page()
    }

    func status() async throws -> BudgetStatus {
        if let budgetStub { return try await budgetStub.status() }
        return BudgetFixtures.status
    }

    func overview(period: String, currency: String?) async throws -> BudgetOverview {
        if let budgetStub { return try await budgetStub.overview(period: period, currency: currency) }
        return BudgetFixtures.overview(period: period, currency: currency ?? "PLN")
    }

    func categories() async throws -> [BudgetCategoryDefinition] {
        if let budgetStub { return try await budgetStub.categories() }
        return BudgetFixtures.categoryCatalog
    }

    func charts(period: String, currency: String?, history: Int) async throws -> BudgetChartSeries? {
        if let budgetStub { return try await budgetStub.charts(period: period, currency: currency, history: history) }
        return BudgetFixtures.chartSeries
    }

    func money() async throws -> BudgetMoney? {
        if let budgetStub { return try await budgetStub.money() }
        return nil
    }
}

private actor BudgetExchangeStub: DevicePairingAPI {
    private(set) var exchangeCount = 0
    private(set) var revokeCount = 0

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        exchangeCount += 1
        let actor = session.actor ?? "u"
        return ExchangedDeviceToken(credential: fakeDeviceToken, scope: .device, actor: actor, owner: actor,
                                    ownerKey: BudgetFixtures.ownerKey, issuedPermissions: [Permission.budgetView.rawValue])
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws { revokeCount += 1 }
}

@MainActor
final class BudgetGateTests: XCTestCase {
    @MainActor
    private struct Fixture {
        let mock = MockHestiaAPI()
        let exchange = BudgetExchangeStub()
        let session: CredentialSessionStore
        let tokens = MemoryDeviceTokenStore()
        let pairing: ReceiptPairing
        let app: AppState
        let transport = CapturingTransport(status: 200, body: BudgetMappingTests.statusJSON)

        init() throws {
            session = try testCredentialSessionStore(origin: BudgetFixtures.origin, token: "v2.test.session")
            pairing = ReceiptPairing(api: exchange, store: tokens, serverURL: { BudgetFixtures.origin })
            app = AppState(api: mock, receiptPairing: pairing, sessionStore: session, events: { AsyncStream { $0.finish() } })
        }

        func client(enabled: Bool = AppConfig.nativeBudgetEnabled) -> APIClient {
            APIClient(transport: transport, receiptPairing: pairing, sessionStore: session, budgetEnabled: { enabled })
        }
    }

    func testBudgetAPIIsOnByDefaultWhenAdvertised() async throws {
        let fixture = try Fixture()
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.app.connect()

        XCTAssertTrue(AppConfig.nativeBudgetEnabled)
        XCTAssertTrue(AppConfig.nativeBudgetEnabledForBuild)
        XCTAssertTrue(fixture.app.nativeBudgetEnabled)
        XCTAssertEqual(fixture.app.serverFeatures?.supports(.budgetNativeRead), true)
        XCTAssertNotNil(fixture.app.budgetAPI)
        let store = try XCTUnwrap(fixture.app.makeBudgetStore())
        await store.load()
        XCTAssertNotNil(store.overview)
    }

    func testBuildDefaultsEnableBudgetAndReceiptReview() {
        // Debug and Release compile the same getters. Nothing hard-codes false.
        XCTAssertTrue(AppConfig.nativeBudgetEnabled)
        XCTAssertTrue(AppConfig.nativeBudgetEnabledForBuild)
        XCTAssertEqual(AppConfig.nativeBudgetEnabled, AppConfig.nativeBudgetEnabledForBuild)
        XCTAssertTrue(AppConfig.receiptReviewEnabled)
        XCTAssertTrue(AppConfig.receiptReviewEnabledForBuild)
        XCTAssertEqual(AppConfig.receiptReviewEnabled, AppConfig.receiptReviewEnabledForBuild)
    }

    func testBudgetAPIRequiresServerFeatureAndViewGrantWhenFlagIsEnabled() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures([.capabilities, .deviceExchange])
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.connect()
        XCTAssertNil(fixture.app.budgetAPI)

        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(.init(user: "u"))
        await fixture.app.refresh()
        XCTAssertNil(fixture.app.budgetAPI)

        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.refresh()
        XCTAssertNotNil(fixture.app.budgetAPI)
    }

    func testZeroBudgetRequestsOn0460() async throws {
        let fixture = try Fixture()
        await fixture.mock.setWhoami(role: "admin")
        await fixture.app.connect()
        XCTAssertEqual(fixture.app.serverFeatures, .legacy)
        await assertNoBudgetRequests(fixture)
    }

    func testZeroBudgetRequestsOnPR2RollbackDespiteBrowserCanView() async throws {
        let fixture = try Fixture()
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.connect()

        await fixture.mock.setFeatures([.capabilities])
        await fixture.app.refresh()
        XCTAssertEqual(fixture.app.capabilities?.ownBudget?.canView, true)
        await assertNoBudgetRequests(fixture)
    }

    func testZeroBudgetRequestsForReceiptOnlyDelegate() async throws {
        let fixture = try Fixture()
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(.init(user: "u", delegatedReceipts: .init(permissions: [.budgetReceiptsAdd], canUse: true)))
        await fixture.app.connect()
        XCTAssertEqual(fixture.app.capabilities?.canUseReceipts, true)
        await assertNoBudgetRequests(fixture)
    }

    func testRevocationOrSwitchTearsDownAndDiscardsLateResponse() async throws {
        for scenario in ["401", "403", "feature loss", "account switch", "origin switch"] {
            let fixture = try Fixture()
            fixture.app.nativeBudgetEnabled = true
            try fixture.tokens.save(BudgetFixtures.device())
            await fixture.mock.setFeatures(BudgetFixtures.features)
            await fixture.mock.setCapabilities(BudgetFixtures.owner)
            await fixture.app.connect()
            let store = try XCTUnwrap(fixture.app.makeBudgetStore())
            await store.load()
            XCTAssertNotNil(store.overview)
            XCTAssertNotNil(store.analyticsOverview, scenario)

            let held = BudgetResponseGate()
            let denial: BudgetError? = switch scenario {
            case "401": .unauthorized
            case "403": .forbidden
            default: nil
            }
            let underlying = MockBudgetAPI(
                monthly: { period, currency in
                    await held.wait()
                    return BudgetFixtures.monthly(period: period, currency: currency ?? "PLN")
                },
                status: {
                    if let denial { throw denial }
                    return BudgetFixtures.status
                }
            )
            await fixture.mock.setBudgetStub(underlying)
            let guarded = try XCTUnwrap(fixture.app.budgetAPI)
            let request = Task { try await guarded.monthlyBudget(period: "2026-11", currency: "PLN") }
            try await waitUntil("budget response held") { await held.isWaiting }

            switch scenario {
            case "401", "403":
                do {
                    _ = try await guarded.status()
                    XCTFail("Expected native Budget denial", file: #filePath, line: #line)
                } catch {
                    XCTAssertEqual(error as? BudgetError, denial, scenario)
                }
            case "feature loss":
                await fixture.mock.setFeatures([.capabilities, .deviceExchange])
                await fixture.app.refresh()
            case "account switch":
                await fixture.app.login(user: "other", password: "fake-password")
            case "origin switch":
                XCTAssertTrue(fixture.app.saveAndConnect("https://hestia.example:8443"))
            default:
                XCTFail("Unknown scenario")
            }

            XCTAssertTrue(store.isCleared, scenario)
            XCTAssertNil(store.overview, scenario)
            XCTAssertNil(store.analyticsOverview, scenario)
            XCTAssertTrue(store.categoryCatalog.isEmpty, scenario)
            XCTAssertNil(store.chartSeries, scenario)
            XCTAssertTrue(store.transactions.isEmpty, scenario)
            XCTAssertNil(store.nextCursor, scenario)

            await held.release()
            do {
                _ = try await request.value
                XCTFail("Expected the stale budget read to be discarded after \(scenario)")
            } catch is CancellationError {}
            if denial != nil {
                let revocations = await fixture.exchange.revokeCount
                XCTAssertEqual(revocations, 0, "\(scenario) must not revoke the device token")
            }
        }
    }

    func testStaleDenialAfterAccountSwitchDoesNotHandleOrClearNewSession() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.connect()
        let oldStore = try XCTUnwrap(fixture.app.makeBudgetStore())
        await oldStore.load()

        let held = BudgetResponseGate()
        await fixture.mock.setBudgetStub(MockBudgetAPI(status: {
            await held.wait()
            throw BudgetError.unauthorized
        }))
        let guarded = try XCTUnwrap(fixture.app.budgetAPI)
        let staleRequest = Task { try await guarded.status() }
        try await waitUntil("the stale account denial") { await held.isWaiting }

        await fixture.mock.setCapabilities(.init(user: "other", ownBudget: BudgetFixtures.owner.ownBudget))
        await fixture.app.login(user: "other", password: "fake-password")
        let newSession = try XCTUnwrap(fixture.session.currentSnapshot())
        XCTAssertEqual(newSession.actor, "other")
        let newStore = try XCTUnwrap(fixture.app.makeBudgetStore())
        await newStore.load()
        XCTAssertNotNil(newStore.overview)
        let handlingCount = fixture.app.budgetDenialHandlingCount
        let exchangeCount = await fixture.exchange.exchangeCount
        let revokeCount = await fixture.exchange.revokeCount

        await held.release()
        do {
            _ = try await staleRequest.value
            XCTFail("Expected the stale denial to be discarded")
        } catch is CancellationError {}

        XCTAssertEqual(fixture.app.budgetDenialHandlingCount, handlingCount)
        XCTAssertEqual(fixture.session.currentSnapshot(), newSession)
        XCTAssertFalse(newStore.isCleared)
        XCTAssertNotNil(newStore.overview)
        XCTAssertNotNil(newStore.analyticsOverview)
        let exchangesAfter = await fixture.exchange.exchangeCount
        let revocationsAfter = await fixture.exchange.revokeCount
        XCTAssertEqual(exchangesAfter, exchangeCount)
        XCTAssertEqual(revocationsAfter, revokeCount)
    }

    func testConcurrentDenialsAreHandledOncePerGeneration() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.connect()
        let store = try XCTUnwrap(fixture.app.makeBudgetStore())
        await store.load()
        let session = try XCTUnwrap(fixture.session.currentSnapshot())
        let firstGate = BudgetResponseGate()
        let secondGate = BudgetResponseGate()
        await fixture.mock.setBudgetStub(MockBudgetAPI(
            overview: { _, _ in
                await firstGate.wait()
                throw BudgetError.forbidden
            },
            categories: {
                await secondGate.wait()
                throw BudgetError.forbidden
            }
        ))
        let guarded = try XCTUnwrap(fixture.app.budgetAPI)
        let first = Task { try await guarded.overview(period: "2026-11", currency: "PLN") }
        let second = Task { try await guarded.categories() }
        try await waitUntil("the first concurrent denial") { await firstGate.isWaiting }
        try await waitUntil("the second concurrent denial") { await secondGate.isWaiting }

        await firstGate.release()
        await secondGate.release()
        var errors: [any Error] = []
        do {
            _ = try await first.value
        } catch { errors.append(error) }
        do {
            _ = try await second.value
        } catch { errors.append(error) }

        XCTAssertEqual(fixture.app.budgetDenialHandlingCount, 1)
        XCTAssertEqual(errors.compactMap { $0 as? BudgetError }, [.forbidden])
        XCTAssertEqual(errors.filter { $0 is CancellationError }.count, 1)
        XCTAssertEqual(fixture.session.currentSnapshot(), session)
        XCTAssertTrue(store.isCleared)
    }

    func testTransientFeatureAdditionDoesNotWidenAndPreservesRollbackState() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        let grants = Capabilities(user: "u", installation: [.calendarView], ownBudget: BudgetFixtures.owner.ownBudget)
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(grants)
        await fixture.app.connect()
        let store = try XCTUnwrap(fixture.app.makeBudgetStore())
        await store.load()
        XCTAssertNil(fixture.app.calendarAPI)

        let expanded = ServerFeatures(
            authContract: 2,
            features: BudgetFixtures.features.features.union([.calendarInstances]),
            qrOrigin: nil,
            isLegacy: false
        )
        await fixture.mock.setFeatures(expanded)
        await fixture.mock.setCapabilitiesError(.timedOut)
        await fixture.app.refresh()

        XCTAssertEqual(fixture.app.serverFeatures, BudgetFixtures.features)
        XCTAssertEqual(fixture.app.capabilities, grants)
        XCTAssertNil(fixture.app.calendarAPI)
        XCTAssertNotNil(fixture.app.budgetAPI)
        XCTAssertFalse(store.isCleared)

        let token = try XCTUnwrap(fixture.tokens.load())
        XCTAssertEqual(fixture.pairing.handleTokenRejection(token, status: 401, code: "device_token_invalid"), .rollback)
        let quarantine = fixture.tokens.loadRollbackQuarantine()
        let journal = fixture.tokens.loadRotationJournal()
        let exchangeCount = await fixture.exchange.exchangeCount

        await fixture.app.refresh()
        try await fixture.app.pairReceiptsByExchange()

        XCTAssertEqual(fixture.app.serverFeatures, BudgetFixtures.features)
        XCTAssertEqual(fixture.app.capabilities, grants)
        XCTAssertNil(fixture.app.calendarAPI)
        XCTAssertEqual(fixture.tokens.loadRollbackQuarantine(), quarantine)
        XCTAssertEqual(fixture.tokens.loadRotationJournal(), journal)
        let exchangesAfter = await fixture.exchange.exchangeCount
        XCTAssertEqual(exchangesAfter, exchangeCount)
    }

    func testFeatureLossIsPublishedWhenCapabilitiesFailTransiently() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        let grants = Capabilities(user: "u", installation: [.calendarView], ownBudget: BudgetFixtures.owner.ownBudget)
        let features = ServerFeatures(
            authContract: 2,
            features: BudgetFixtures.features.features.union([.calendarInstances]),
            qrOrigin: nil,
            isLegacy: false
        )
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures(features)
        await fixture.mock.setCapabilities(grants)
        await fixture.app.connect()
        let store = try XCTUnwrap(fixture.app.makeBudgetStore())
        await store.load()
        XCTAssertNotNil(store.overview)
        let agenda = try XCTUnwrap(fixture.app.makeAgendaStore())
        await agenda.load()
        XCTAssertFalse(agenda.isDiscarded)

        await fixture.mock.setFeatures([.capabilities, .deviceExchange])
        await fixture.mock.setCapabilitiesError(.timedOut)
        await fixture.app.refresh()

        XCTAssertEqual(fixture.app.serverFeatures?.features, [.capabilities, .deviceExchange])
        XCTAssertEqual(fixture.app.capabilities, grants)
        XCTAssertEqual(fixture.app.phase, .ready)
        XCTAssertNil(fixture.app.budgetAPI)
        XCTAssertNil(fixture.app.calendarAPI)
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.overview)
        XCTAssertTrue(agenda.isDiscarded)
    }

    func testFailurePhaseClosesBudgetAndPreventsNewStore() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        try fixture.tokens.save(BudgetFixtures.device())
        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.connect()
        let store = try XCTUnwrap(fixture.app.makeBudgetStore())
        await store.load()
        XCTAssertNotNil(store.overview)

        await fixture.mock.setSceneError(.timedOut)
        await fixture.app.allLights(on: true)

        XCTAssertEqual(fixture.app.phase, .failed(.timedOut))
        XCTAssertTrue(store.isCleared)
        XCTAssertNil(store.overview)
        XCTAssertNil(fixture.app.makeBudgetStore())
    }

    func testBudgetViewOnlyOwnerExchangesAndDispatchesOnlyWhenAllFourGatesPass() async throws {
        let fixture = try Fixture()
        fixture.app.nativeBudgetEnabled = true
        await fixture.mock.setFeatures([.capabilities, .deviceExchange])
        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.connect()
        await assertNoBudgetRequests(fixture, enabled: true)

        await fixture.mock.setFeatures(BudgetFixtures.features)
        await fixture.mock.setCapabilities(.init(user: "u", ownBudget: .init(
            permissions: [], canView: true, canUseReceipts: false, canManageDevices: true
        )))
        await fixture.app.refresh()
        await assertNoBudgetRequests(fixture, enabled: true)
        let exchangesWithoutEligibility = await fixture.exchange.exchangeCount
        XCTAssertEqual(exchangesWithoutEligibility, 0)

        await fixture.mock.setCapabilities(BudgetFixtures.owner)
        await fixture.app.refresh()
        let exchangesWithEligibility = await fixture.exchange.exchangeCount
        XCTAssertEqual(exchangesWithEligibility, 1)
        XCTAssertEqual(fixture.app.capabilities?.canUseReceipts, false)

        let issued = try XCTUnwrap(fixture.tokens.load())
        XCTAssertEqual(issued.deviceScope, .device)
        XCTAssertEqual(issued.issuedPermissions, [Permission.budgetView.rawValue])
        XCTAssertEqual(issued.lastUsableCeiling, [Permission.budgetView.rawValue])
        try fixture.tokens.save(BudgetFixtures.device(permissions: [.budgetReceiptsAdd]))
        await assertNoBudgetRequests(fixture, enabled: true)
        try fixture.tokens.save(BudgetFixtures.device(scope: .receipts))
        await assertNoBudgetRequests(fixture, enabled: true)
        try fixture.tokens.save(issued)
        XCTAssertNotNil(fixture.app.budgetAPI)
        _ = try await fixture.client(enabled: true).status()
        XCTAssertEqual(fixture.transport.last?.request.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)")
        XCTAssertNil(fixture.transport.last?.request.headerFields[.cookie])
    }

    private func assertNoBudgetRequests(_ fixture: Fixture, enabled: Bool = AppConfig.nativeBudgetEnabled,
                                        file: StaticString = #filePath, line: UInt = #line) async {
        XCTAssertNil(fixture.app.budgetAPI, file: file, line: line)
        XCTAssertNil(fixture.app.makeBudgetStore(), file: file, line: line)
        do {
            _ = try await fixture.client(enabled: enabled).status()
            XCTFail("Expected the read to be blocked", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BudgetError, .forbidden, file: file, line: line)
        }
        XCTAssertNil(fixture.transport.last, file: file, line: line)
    }
}

@MainActor
final class BudgetAuthTests: XCTestCase {
    private let operations = [
        ("getBudgetAnalyticsMonthlyBudget", "/api/budget/analytics/monthly-budget"),
        ("getBudgetAnalyticsMonthlyBudgetCharts", "/api/budget/analytics/monthly-budget/charts"),
        ("getBudgetAnalyticsTransactions", "/api/budget/analytics/transactions"),
        ("getBudgetAnalyticsOverview", "/api/budget/analytics/overview"),
        ("getBudgetAnalyticsCategories", "/api/budget/analytics/categories"),
        ("getBudgetAnalyticsMoney", "/api/budget/analytics/money"),
        ("getBudgetStatus", "/api/budget/status"),
    ]

    func testBudgetReadsUseTheDeviceTokenAndNeverTheSessionBearerOrCookie() async throws {
        let server = BudgetFixtures.origin
        let sessionStore = try testCredentialSessionStore(origin: server, token: "fake-session-token")
        let middleware = BearerAuthMiddleware(
            session: sessionStore.currentSnapshot(),
            receiptPairing: BudgetFixtures.paired(sessionStore),
            budgetEnabled: { true }
        )
        for (operation, path) in operations {
            let transport = CapturingTransport(status: 200, body: "{}")
            var request = HTTPRequest(method: .get, scheme: server.scheme, authority: server.host, path: path)
            request.headerFields[.cookie] = "fake-cookie"
            _ = try await middleware.intercept(request, body: nil, baseURL: server, operationID: operation) { request, body, url in
                try await transport.send(request, body: body, baseURL: url, operationID: operation)
            }
            let sent = try XCTUnwrap(transport.last?.request)
            XCTAssertEqual(sent.headerFields[.authorization], "Bearer fake-device-token", path)
            XCTAssertNil(sent.headerFields[.cookie], path)
            let expectedVersion = [
                Operations.GetBudgetAnalyticsTransactions.id: "0.60.0", Operations.GetBudgetAnalyticsMoney.id: "0.110.0",
                Operations.GetBudgetAnalyticsMonthlyBudget.id: "0.142.0",
            ][operation]
            XCTAssertEqual(sent.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!], expectedVersion, path)
        }
    }

    func testBudgetReadsWithoutADeviceTokenSendNothing() async throws {
        let server = BudgetFixtures.origin
        let sessionStore = try testCredentialSessionStore(origin: server, token: "fake-session-token")
        let pairing = ReceiptPairing(store: MemoryDeviceTokenStore())
        pairing.bindSessionStore(sessionStore)
        pairing.setServerFeatures(BudgetFixtures.features, capabilities: BudgetFixtures.owner)
        let middleware = BearerAuthMiddleware(
            session: sessionStore.currentSnapshot(),
            receiptPairing: pairing,
            budgetEnabled: { true }
        )
        for (operation, path) in operations {
            let transport = CapturingTransport(status: 200, body: "{}")
            let request = HTTPRequest(method: .get, scheme: server.scheme, authority: server.host, path: path)
            do {
                _ = try await middleware.intercept(request, body: nil, baseURL: server, operationID: operation) { request, body, url in
                    try await transport.send(request, body: body, baseURL: url, operationID: operation)
                }
                XCTFail("expected forbidden for \(path)")
            } catch let error as BudgetError {
                XCTAssertEqual(error, .forbidden)
            }
            XCTAssertNil(transport.last, path)
        }
    }

    func testBudgetReadsRejectMismatchedCapturedScopeBeforeSending() async throws {
        let server = BudgetFixtures.origin
        let sessionStore = try testCredentialSessionStore(origin: server, token: "fake-session-token")
        let scope = ReceiptSessionScope(
            origin: server, actor: "different-account",
            ownerKey: BudgetFixtures.ownerKey, credential: fakeDeviceToken
        )
        let middleware = BearerAuthMiddleware(
            session: sessionStore.currentSnapshot(), receiptPairing: BudgetFixtures.paired(sessionStore),
            receiptScope: scope, budgetEnabled: { true }
        )
        for (operation, path) in operations {
            let transport = CapturingTransport(status: 200, body: "{}")
            let request = HTTPRequest(method: .get, scheme: server.scheme, authority: server.host, path: path)
            do {
                _ = try await middleware.intercept(request, body: nil, baseURL: server, operationID: operation) { request, body, url in
                    try await transport.send(request, body: body, baseURL: url, operationID: operation)
                }
                XCTFail("Expected scope mismatch for \(path)")
            } catch is CancellationError {}
            XCTAssertNil(transport.last, path)
        }
    }

    func testBudgetReadsUseTheDeviceTokenWithTheBuildDefault() async throws {
        let server = BudgetFixtures.origin
        let sessionStore = try testCredentialSessionStore(origin: server, token: "fake-session-token")
        let middleware = BearerAuthMiddleware(
            session: sessionStore.currentSnapshot(),
            receiptPairing: BudgetFixtures.paired(sessionStore)
        )
        for (operation, path) in operations {
            let transport = CapturingTransport(status: 200, body: "{}")
            var request = HTTPRequest(method: .get, scheme: server.scheme, authority: server.host, path: path)
            request.headerFields[.cookie] = "fake-cookie"
            _ = try await middleware.intercept(request, body: nil, baseURL: server, operationID: operation) { request, body, url in
                try await transport.send(request, body: body, baseURL: url, operationID: operation)
            }
            let sent = try XCTUnwrap(transport.last?.request, path)
            XCTAssertEqual(sent.headerFields[.authorization], "Bearer \(fakeDeviceToken.token)", path)
            XCTAssertNil(sent.headerFields[.cookie], path)
        }

        let disabled = BearerAuthMiddleware(
            session: sessionStore.currentSnapshot(),
            receiptPairing: BudgetFixtures.paired(sessionStore),
            budgetEnabled: { false }
        )
        for (operation, path) in operations {
            let transport = CapturingTransport(status: 200, body: "{}")
            let request = HTTPRequest(method: .get, scheme: server.scheme, authority: server.host, path: path)
            do {
                _ = try await disabled.intercept(request, body: nil, baseURL: server, operationID: operation) { request, body, url in
                    try await transport.send(request, body: body, baseURL: url, operationID: operation)
                }
                XCTFail("expected forbidden for \(path)")
            } catch let error as BudgetError {
                XCTAssertEqual(error, .forbidden, path)
            }
            XCTAssertNil(transport.last, path)
        }
    }
}
