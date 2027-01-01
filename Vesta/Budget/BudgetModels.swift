import Foundation

struct BudgetSummary: Equatable, Sendable {
    let startBudget: Decimal
    let spent: Decimal
    let remaining: Decimal
}

struct BudgetPace: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case historical
        case noBudget
        case alreadyReached
        case noPositivePace
        case runsOut
        case withinBudget
    }

    let status: Status
    let budget: Decimal
    let projectedMonthSpend: Decimal?
    let exhaustionDay: Int?
}

struct BudgetCategoryLimit: Hashable, Sendable {
    enum Status: Hashable, Sendable {
        case within
        case approaching
        case atLimit
        case exceeded
    }

    let monthlyLimit: Decimal
    let remaining: Decimal
    let overBy: Decimal
    let percentUsedFloor: Decimal
    let warningPercent: Int
    let status: Status

    var isOver: Bool { status == .exceeded }
}

struct BudgetCategory: Identifiable, Hashable, Sendable {
    let categoryID: String?
    let name: String?
    let isOneOff: Bool
    let oneOffKey: String?
    let expenses: Decimal
    let refunds: Decimal
    let netSpending: Decimal
    let limit: BudgetCategoryLimit?
    /// Hestia's `color_hue` for this row, when it reports one; see `BudgetCategoryHue`.
    let colorHue: Int?

    var id: String {
        if let oneOffKey { return oneOffKey }
        if isOneOff { return "one-off:\(categoryID ?? "uncategorised"):\(name ?? "")" }
        return categoryID ?? "uncategorised"
    }

    // The limit can include one-offs and descendant categories outside this row's net spending.
    var displayedSpending: Decimal {
        guard let limit else { return netSpending }
        return limit.monthlyLimit - limit.remaining + limit.overBy
    }

    init(
        categoryID: String?,
        name: String?,
        isOneOff: Bool = false,
        oneOffKey: String? = nil,
        expenses: Decimal,
        refunds: Decimal,
        netSpending: Decimal,
        limit: BudgetCategoryLimit?,
        colorHue: Int? = nil
    ) {
        self.categoryID = categoryID
        self.name = name
        self.isOneOff = isOneOff
        self.oneOffKey = oneOffKey
        self.expenses = expenses
        self.refunds = refunds
        self.netSpending = netSpending
        self.limit = limit
        self.colorHue = colorHue
    }
}

struct BudgetMonthly: Equatable, Sendable {
    let period: String
    let currentMonth: String?
    let currency: String
    let availableCurrencies: [String]
    let ledgerAsOf: Date?
    let summary: BudgetSummary?
    let pace: BudgetPace?
    let forecast: BudgetForecast.State
    let savingsRunway: BudgetSavingsRunway?
    let categories: [BudgetCategory]

    var isCurrentMonth: Bool { period == currentMonth }

    /// Largest first, by the amount each row shows.
    var categoriesBySpending: [BudgetCategory] {
        categories.sorted { $0.displayedSpending > $1.displayedSpending }
    }

    init(
        period: String,
        currentMonth: String? = nil,
        currency: String,
        availableCurrencies: [String],
        ledgerAsOf: Date? = nil,
        summary: BudgetSummary?,
        pace: BudgetPace?,
        forecast: BudgetForecast.State = .notOffered,
        savingsRunway: BudgetSavingsRunway? = nil,
        categories: [BudgetCategory]
    ) {
        self.period = period
        self.currentMonth = currentMonth
        self.currency = currency
        self.availableCurrencies = availableCurrencies
        self.ledgerAsOf = ledgerAsOf
        self.summary = summary
        self.pace = pace
        self.forecast = forecast
        self.savingsRunway = savingsRunway
        self.categories = categories
    }
}

struct BudgetTransaction: Identifiable, Equatable, Sendable {
    let id: String
    let accountID: String
    let entryReference: String
    let amount: Decimal
    let creditDebitIndicator: BudgetAnalyticsTransactionWire.CreditDebitIndicatorPayload
    let currency: String
    let bookingDate: String?
    let payee: String?
    let details: String?
    let categoryID: String?
    let kind: String
    let receipt: BudgetTransactionReceipt?

    var isCredit: Bool { creditDebitIndicator == .crdt }

    var signedAmount: Decimal? {
        switch creditDebitIndicator {
        case .crdt: amount
        case .dbit: -amount
        case .unknown: nil
        }
    }

    func formattedAmount(locale: Locale) -> String {
        let value = (signedAmount ?? abs(amount)).formatted(.currency(code: currency).locale(locale))
        return isCredit ? "+\(value)" : value
    }
}

struct BudgetTransactionReceipt: Equatable, Sendable {
    let shopName: String?
    let total: Decimal?
    let currency: String?
    let status: BudgetAnalyticsTransactionReceiptWire.Status

    init(wire: Components.Schemas.BudgetAnalyticsTransactionReceipt) {
        shopName = wire.shopName
        total = wire.total.flatMap { try? BudgetWire.decimal($0) }
        currency = wire.currency
        status = wire.status
    }
}

struct BudgetTransactionPage: Equatable, Sendable {
    let transactions: [BudgetTransaction]
    let nextCursor: String?
    let filteredTotal: Int
}

struct BudgetStatus: Equatable, Sendable {
    let dataAsOf: Date?
}

struct BudgetCurrencyTotal: Equatable, Sendable {
    let currency: String
    let expenses: Decimal
    let refunds: Decimal
    let netSpending: Decimal
    let income: Decimal
}

struct BudgetOverviewCategory: Identifiable, Equatable, Sendable {
    let categoryID: String?
    let name: String?
    let isOneOff: Bool
    let oneOffKey: String?
    let currency: String
    let expenses: Decimal
    let refunds: Decimal
    let netSpending: Decimal
    let archived: Bool

    var id: String {
        if let oneOffKey { return oneOffKey }
        if isOneOff { return "one-off:\(categoryID ?? "uncategorised"):\(name ?? ""):\(currency)" }
        return "\(categoryID ?? "uncategorised"):\(currency)"
    }
}

struct BudgetOverview: Equatable, Sendable {
    let period: String
    let currencies: [BudgetCurrencyTotal]
    let categories: [BudgetOverviewCategory]
}

struct BudgetCategoryDefinition: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let displayName: String?
    let parentID: String?
    let colorHue: Int?
    let archived: Bool
    let translations: [String: String]

    var title: String { displayName ?? name }
}

struct BudgetChartPoint: Identifiable, Equatable, Sendable {
    let date: String
    let cumulativeSpent: Decimal

    var id: String { date }
}

struct BudgetChartMonth: Identifiable, Equatable, Sendable {
    let period: String
    let startBudget: Decimal
    let spent: Decimal

    var id: String { period }
}

struct BudgetChartSeries: Equatable, Sendable {
    let daily: [BudgetChartPoint]
    let months: [BudgetChartMonth]
}

enum BudgetWire {
    static let posix = Locale(identifier: "en_US_POSIX")

    static func decimal(_ raw: String) throws -> Decimal {
        guard let value = Decimal(string: raw, locale: posix) else { throw BudgetError.failed }
        return value
    }

    /// The start of a day such as "2026-12-14". Nil if it isn't a date.
    static func day(_ raw: String) -> Date? {
        try? Date(raw, strategy: Date.ISO8601FormatStyle(timeZone: BudgetStore.warsawTimeZone).year().month().day())
    }

    static func ratio(_ raw: Components.Schemas.BudgetAnalyticsMonthlyBudgetRatio?) throws -> Decimal? {
        guard let raw else { return nil }
        return try decimal(raw.numerator) / Decimal(raw.denominator)
    }
}

extension BudgetSummary {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetSummary) throws {
        startBudget = try BudgetWire.decimal(wire.startBudget)
        spent = try BudgetWire.decimal(wire.spent)
        remaining = try BudgetWire.decimal(wire.remaining)
    }
}

extension BudgetPace {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetPace) throws {
        status = switch wire.status {
        case .historical: .historical
        case .noBudget: .noBudget
        case .alreadyReached: .alreadyReached
        case .noPositivePace: .noPositivePace
        case .runsOut: .runsOut
        case .withinBudget: .withinBudget
        }
        budget = try BudgetWire.decimal(wire.budget)
        projectedMonthSpend = try BudgetWire.ratio(wire.projectedMonthSpend)
        exhaustionDay = wire.exhaustionDay
    }
}

extension BudgetCategoryLimit {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetCategoryLimit) throws {
        monthlyLimit = try BudgetWire.decimal(wire.monthlyLimit)
        remaining = try BudgetWire.decimal(wire.remaining)
        overBy = try BudgetWire.decimal(wire.overBy)
        percentUsedFloor = try BudgetWire.decimal(wire.percentUsedFloor)
        warningPercent = wire.warningPercent
        status = switch wire.status {
        case .within: .within
        case .approaching: .approaching
        case .atLimit: .atLimit
        case .exceeded: .exceeded
        }
    }
}

extension BudgetCategory {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetCategorySpend) throws {
        categoryID = wire.categoryId
        name = wire.displayLabel ?? wire.displayName ?? wire.name
        isOneOff = wire.oneOff || wire.oneOffKey != nil
        oneOffKey = wire.oneOffKey
        expenses = try BudgetWire.decimal(wire.expenses)
        refunds = try BudgetWire.decimal(wire.refunds)
        netSpending = try BudgetWire.decimal(wire.netSpending)
        limit = try wire.limit.map(BudgetCategoryLimit.init(wire:))
        colorHue = BudgetCategoryHue.valid(wire.colorHue)
    }
}

extension BudgetMonthly {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudget) throws {
        period = wire.period
        currentMonth = wire.currentMonth
        currency = wire.currency
        availableCurrencies = wire.availableCurrencies
        ledgerAsOf = wire.coverage.ledgerAsOf.map(Date.init(timeIntervalSince1970:))
        summary = try wire.summary.map(BudgetSummary.init(wire:))
        pace = try wire.pace.map(BudgetPace.init(wire:))
        forecast = try BudgetForecast.State(wire: wire)
        savingsRunway = try wire.savingsRunway.flatMap(BudgetSavingsRunway.init(wire:))
        categories = try wire.categorySpend.map(BudgetCategory.init(wire:))
    }
}

extension BudgetTransaction {
    init(wire: Components.Schemas.BudgetAnalyticsTransaction) throws {
        accountID = wire.accountId
        entryReference = wire.entryReference
        id = "\(wire.accountId)\u{1f}\(wire.entryReference)"
        amount = try BudgetWire.decimal(wire.amount)
        creditDebitIndicator = wire.creditDebitIndicator
        currency = wire.currency
        bookingDate = wire.bookingDate ?? wire.valueDate ?? wire.transactionDate
        payee = switch creditDebitIndicator {
        case .crdt: wire.metadata?.debtorName
        case .dbit: wire.metadata?.creditorName
        case .unknown: wire.metadata?.creditorName ?? wire.metadata?.debtorName
        }
        let details = wire.remittanceInformation.filter { !$0.isEmpty }.joined(separator: " · ")
        self.details = details.isEmpty ? nil : details
        categoryID = wire.effective.categoryId
        kind = wire.effective.kind
        receipt = wire.receipt.map(BudgetTransactionReceipt.init(wire:))
    }
}

// Keep the optional anyOf-null receipt alongside the existing generated field types.
struct BudgetAnalyticsTransactionWire: Codable, Hashable, Sendable {
    enum CreditDebitIndicatorPayload: String, Codable, Hashable, Sendable, CaseIterable, APIResponseStringEnum {
        case crdt = "CRDT", dbit = "DBIT", unknown
    }

    enum StatusPayload: String, Codable, Hashable, Sendable, CaseIterable, APIResponseStringEnum {
        case book = "BOOK", unknown
    }

    let accountId: String
    let amount: String
    let annotation: Components.Schemas.BudgetAnalyticsAnnotation
    let apiObservedAt: Double?
    let bookingDate: String?
    let counterpartyAccount: String?
    let counterpartyAccountKey: String?
    let creditDebitIndicator: CreditDebitIndicatorPayload
    let currency: String
    let effective: Components.Schemas.BudgetAnalyticsEffective
    let entryReference: String
    let fingerprint: String
    let metadata: Components.Schemas.BudgetAnalyticsMetadata?
    let observedAt: Double
    let receipt: Components.Schemas.BudgetAnalyticsTransactionReceipt?
    let remittanceInformation: [String]
    let source: String
    let status: StatusPayload
    let transactionDate: String?
    let transfer: Components.Schemas.BudgetAnalyticsTransactionTransfer
    let transferFingerprint: String
    let valueDate: String?

    private enum CodingKeys: String, CodingKey {
        case accountId = "account_id", amount, annotation, apiObservedAt = "api_observed_at"
        case bookingDate = "booking_date", counterpartyAccount = "counterparty_account"
        case counterpartyAccountKey = "counterparty_account_key", creditDebitIndicator = "credit_debit_indicator"
        case currency, effective, entryReference = "entry_reference", fingerprint, metadata, observedAt = "observed_at"
        case receipt, remittanceInformation = "remittance_information", source, status
        case transactionDate = "transaction_date", transfer, transferFingerprint = "transfer_fingerprint", valueDate = "value_date"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try values.decode(String.self, forKey: .accountId)
        amount = try values.decode(String.self, forKey: .amount)
        annotation = try values.decode(Components.Schemas.BudgetAnalyticsAnnotation.self, forKey: .annotation)
        apiObservedAt = try values.decodeIfPresent(Double.self, forKey: .apiObservedAt)
        bookingDate = try values.decodeIfPresent(String.self, forKey: .bookingDate)
        counterpartyAccount = try values.decodeIfPresent(String.self, forKey: .counterpartyAccount)
        counterpartyAccountKey = try values.decodeIfPresent(String.self, forKey: .counterpartyAccountKey)
        creditDebitIndicator = try values.decode(CreditDebitIndicatorPayload.self, forKey: .creditDebitIndicator)
        currency = try values.decode(String.self, forKey: .currency)
        effective = try values.decode(Components.Schemas.BudgetAnalyticsEffective.self, forKey: .effective)
        entryReference = try values.decode(String.self, forKey: .entryReference)
        fingerprint = try values.decode(String.self, forKey: .fingerprint)
        metadata = try values.decodeIfPresent(Components.Schemas.BudgetAnalyticsMetadata.self, forKey: .metadata)
        observedAt = try values.decode(Double.self, forKey: .observedAt)
        // A malformed receipt summary only affects the chip on this row.
        receipt = try? values.decodeIfPresent(Components.Schemas.BudgetAnalyticsTransactionReceipt.self, forKey: .receipt)
        remittanceInformation = try values.decode([String].self, forKey: .remittanceInformation)
        source = try values.decode(String.self, forKey: .source)
        status = try values.decode(StatusPayload.self, forKey: .status)
        transactionDate = try values.decodeIfPresent(String.self, forKey: .transactionDate)
        transfer = try values.decode(Components.Schemas.BudgetAnalyticsTransactionTransfer.self, forKey: .transfer)
        transferFingerprint = try values.decode(String.self, forKey: .transferFingerprint)
        valueDate = try values.decodeIfPresent(String.self, forKey: .valueDate)
    }
}

extension BudgetTransactionPage {
    init(wire: Components.Schemas.BudgetAnalyticsTransactions) throws {
        transactions = try wire.transactions.map(BudgetTransaction.init(wire:))
        nextCursor = wire.nextCursor
        filteredTotal = wire.filteredTotal
    }
}

/// Pinned `BudgetConnectionStatus` keeps `request_limits` required. A delegated
/// status omits it; decode that omission as no shared limit state.
struct BudgetConnectionStatusWire: Codable, Hashable, Sendable {
    var accounts: [Components.Schemas.BudgetAccountStatus]
    var configuredAccounts: Int
    var connection: String
    var controlVersion: Int
    var enabled: Bool
    var failures: Int
    var lastAttempt: Double?
    var lastError: String?
    var lastSuccess: Double?
    var nextAttempt: Double
    var offlineImports: Int
    var offlineTransactions: Int
    var offlineUnresolved: Int
    var owner: String
    var paused: Bool
    var renewalDue: Bool
    var requestLimits: Components.Schemas.BudgetSharedState?
    var selectedAccounts: Int
    var selectionPolicyVersion: Int
    var transactions: Int
    var uncertainTransactions: Int
    var unresolved: Int
    var validUntil: Double?

    private enum CodingKeys: String, CodingKey {
        case accounts
        case configuredAccounts = "configured_accounts"
        case connection
        case controlVersion = "control_version"
        case enabled
        case failures
        case lastAttempt = "last_attempt"
        case lastError = "last_error"
        case lastSuccess = "last_success"
        case nextAttempt = "next_attempt"
        case offlineImports = "offline_imports"
        case offlineTransactions = "offline_transactions"
        case offlineUnresolved = "offline_unresolved"
        case owner
        case paused
        case renewalDue = "renewal_due"
        case requestLimits = "request_limits"
        case selectedAccounts = "selected_accounts"
        case selectionPolicyVersion = "selection_policy_version"
        case transactions
        case uncertainTransactions = "uncertain_transactions"
        case unresolved
        case validUntil = "valid_until"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try values.decode([Components.Schemas.BudgetAccountStatus].self, forKey: .accounts)
        configuredAccounts = try values.decode(Int.self, forKey: .configuredAccounts)
        connection = try values.decode(String.self, forKey: .connection)
        controlVersion = try values.decode(Int.self, forKey: .controlVersion)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        failures = try values.decode(Int.self, forKey: .failures)
        lastAttempt = try values.decodeIfPresent(Double.self, forKey: .lastAttempt)
        lastError = try values.decodeIfPresent(String.self, forKey: .lastError)
        lastSuccess = try values.decodeIfPresent(Double.self, forKey: .lastSuccess)
        nextAttempt = try values.decode(Double.self, forKey: .nextAttempt)
        offlineImports = try values.decode(Int.self, forKey: .offlineImports)
        offlineTransactions = try values.decode(Int.self, forKey: .offlineTransactions)
        offlineUnresolved = try values.decode(Int.self, forKey: .offlineUnresolved)
        owner = try values.decode(String.self, forKey: .owner)
        paused = try values.decode(Bool.self, forKey: .paused)
        renewalDue = try values.decode(Bool.self, forKey: .renewalDue)
        requestLimits = try values.decodeIfPresent(Components.Schemas.BudgetSharedState.self, forKey: .requestLimits)
        selectedAccounts = try values.decode(Int.self, forKey: .selectedAccounts)
        selectionPolicyVersion = try values.decode(Int.self, forKey: .selectionPolicyVersion)
        transactions = try values.decode(Int.self, forKey: .transactions)
        uncertainTransactions = try values.decode(Int.self, forKey: .uncertainTransactions)
        unresolved = try values.decode(Int.self, forKey: .unresolved)
        validUntil = try values.decodeIfPresent(Double.self, forKey: .validUntil)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(accounts, forKey: .accounts)
        try values.encode(configuredAccounts, forKey: .configuredAccounts)
        try values.encode(connection, forKey: .connection)
        try values.encode(controlVersion, forKey: .controlVersion)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(failures, forKey: .failures)
        try values.encodeIfPresent(lastAttempt, forKey: .lastAttempt)
        try values.encodeIfPresent(lastError, forKey: .lastError)
        try values.encodeIfPresent(lastSuccess, forKey: .lastSuccess)
        try values.encode(nextAttempt, forKey: .nextAttempt)
        try values.encode(offlineImports, forKey: .offlineImports)
        try values.encode(offlineTransactions, forKey: .offlineTransactions)
        try values.encode(offlineUnresolved, forKey: .offlineUnresolved)
        try values.encode(owner, forKey: .owner)
        try values.encode(paused, forKey: .paused)
        try values.encode(renewalDue, forKey: .renewalDue)
        try values.encodeIfPresent(requestLimits, forKey: .requestLimits)
        try values.encode(selectedAccounts, forKey: .selectedAccounts)
        try values.encode(selectionPolicyVersion, forKey: .selectionPolicyVersion)
        try values.encode(transactions, forKey: .transactions)
        try values.encode(uncertainTransactions, forKey: .uncertainTransactions)
        try values.encode(unresolved, forKey: .unresolved)
        try values.encodeIfPresent(validUntil, forKey: .validUntil)
    }
}

extension BudgetStatus {
    init(wire: Components.Schemas.BudgetStatus) {
        let timestamps = wire.status.flatMap { connection in
            [connection.lastSuccess] + connection.accounts.flatMap { account in
                [account.lastSuccess, account.components.transactions.lastSuccess, account.components.balances.lastSuccess]
            }
        }
        dataAsOf = timestamps.compactMap { $0 }.max().map(Date.init(timeIntervalSince1970:))
    }
}

extension BudgetCurrencyTotal {
    init(wire: Components.Schemas.BudgetAnalyticsCurrency) throws {
        currency = wire.currency
        expenses = try BudgetWire.decimal(wire.expenses)
        refunds = try BudgetWire.decimal(wire.refunds)
        netSpending = try BudgetWire.decimal(wire.netSpending)
        income = try BudgetWire.decimal(wire.income)
    }
}

extension BudgetOverviewCategory {
    init(wire: Components.Schemas.BudgetAnalyticsCategoryTotal) throws {
        categoryID = wire.categoryId
        name = wire.displayLabel ?? wire.displayName ?? wire.name
        isOneOff = wire.oneOff || wire.oneOffKey != nil
        oneOffKey = wire.oneOffKey
        currency = wire.currency
        expenses = try BudgetWire.decimal(wire.expenses)
        refunds = try BudgetWire.decimal(wire.refunds)
        netSpending = try BudgetWire.decimal(wire.netSpending)
        archived = wire.archived
    }
}

extension BudgetOverview {
    init(wire: Components.Schemas.BudgetAnalyticsOverview) throws {
        period = wire.period
        currencies = try wire.currencies.map(BudgetCurrencyTotal.init(wire:))
        categories = try wire.categories.map(BudgetOverviewCategory.init(wire:))
    }
}

extension BudgetCategoryDefinition {
    init(wire: Components.Schemas.BudgetAnalyticsCategory) {
        id = wire.id
        name = wire.name
        displayName = wire.displayName
        parentID = wire.parentId
        colorHue = wire.colorHue
        archived = wire.archived
        translations = wire.translations ?? [:]
    }
}

extension BudgetChartPoint {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetDailyPoint) throws {
        date = wire.date
        cumulativeSpent = try BudgetWire.decimal(wire.cumulativeSpent)
    }
}

extension BudgetChartMonth {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetSeriesMonth) throws {
        period = wire.period
        startBudget = try BudgetWire.decimal(wire.startBudget)
        spent = try BudgetWire.decimal(wire.spent)
    }
}

extension BudgetChartSeries {
    init(wire: Components.Schemas.BudgetAnalyticsMonthlyBudgetSeries) throws {
        daily = try wire.daily.map(BudgetChartPoint.init(wire:))
        months = try wire.months.map(BudgetChartMonth.init(wire:))
    }
}

struct BudgetAnalyticsCategoryWire: Codable, Hashable, Sendable {
    let archived: Bool
    let colorHue: Int?
    let createdAt: Double
    let displayName: String?
    let id: String
    let name: String
    let parentId: String?
    let translations: [String: String]?
    let updatedAt: Double
    let version: Int

    private enum CodingKeys: String, CodingKey {
        case archived, colorHue = "color_hue", createdAt = "created_at", displayName = "display_name"
        case id, name, parentId = "parent_id", translations, updatedAt = "updated_at", version
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        archived = try values.decode(Bool.self, forKey: .archived)
        colorHue = try values.decodeIfPresent(Int.self, forKey: .colorHue)
        createdAt = try values.decode(Double.self, forKey: .createdAt)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        guard values.contains(.parentId) else {
            throw DecodingError.keyNotFound(
                CodingKeys.parentId,
                .init(codingPath: values.codingPath, debugDescription: "Required parent_id is missing")
            )
        }
        parentId = try values.decodeIfPresent(String.self, forKey: .parentId)
        translations = try values.decodeIfPresent([String: String].self, forKey: .translations)
        updatedAt = try values.decode(Double.self, forKey: .updatedAt)
        version = try values.decode(Int.self, forKey: .version)
    }
}

struct BudgetAnalyticsCategoryTotalWire: Codable, Hashable, Sendable {
    let archived: Bool
    let categoryId: String?
    let currency: String
    let displayLabel: String?
    let displayName: String?
    let expenses: String
    let name: String?
    let netSpending: String
    let oneOff: Bool
    let oneOffKey: String?
    let refunds: String

    private enum CodingKeys: String, CodingKey {
        case archived, categoryId = "category_id", currency, displayLabel = "display_label"
        case displayName = "display_name", expenses, name, netSpending = "net_spending"
        case oneOff = "one_off", oneOffKey = "one_off_key", refunds
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        archived = try values.decode(Bool.self, forKey: .archived)
        guard values.contains(.categoryId) else {
            throw DecodingError.keyNotFound(
                CodingKeys.categoryId,
                .init(codingPath: values.codingPath, debugDescription: "Required category_id is missing")
            )
        }
        categoryId = try values.decodeIfPresent(String.self, forKey: .categoryId)
        currency = try values.decode(String.self, forKey: .currency)
        displayLabel = try values.decodeIfPresent(String.self, forKey: .displayLabel)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        expenses = try values.decode(String.self, forKey: .expenses)
        guard values.contains(.name) else {
            throw DecodingError.keyNotFound(
                CodingKeys.name,
                .init(codingPath: values.codingPath, debugDescription: "Required name is missing")
            )
        }
        name = try values.decodeIfPresent(String.self, forKey: .name)
        netSpending = try values.decode(String.self, forKey: .netSpending)
        oneOff = try values.decodeBudgetOneOff(forKey: .oneOff)
        oneOffKey = try values.decodeIfPresent(String.self, forKey: .oneOffKey)
        refunds = try values.decode(String.self, forKey: .refunds)
    }
}

struct BudgetAnalyticsMonthlyBudgetChartsWire: Codable, Hashable, Sendable {
    let budget: Components.Schemas.BudgetAnalyticsMonthlyBudget
    let series: Components.Schemas.BudgetAnalyticsMonthlyBudgetSeries?

    private enum CodingKeys: String, CodingKey {
        case budget, series
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        budget = try values.decode(Components.Schemas.BudgetAnalyticsMonthlyBudget.self, forKey: .budget)
        guard values.contains(.series) else {
            throw DecodingError.keyNotFound(
                CodingKeys.series,
                .init(codingPath: values.codingPath, debugDescription: "Required series is missing")
            )
        }
        series = try values.decodeIfPresent(Components.Schemas.BudgetAnalyticsMonthlyBudgetSeries.self, forKey: .series)
    }
}

struct BudgetAnalyticsMonthlyBudgetSeriesCategoryWire: Codable, Hashable, Sendable {
    let categoryId: String?
    let displayLabel: String?
    let displayName: String?
    let name: String?
    let netSpending: String
    let oneOff: Bool
    let oneOffKey: String?

    private enum CodingKeys: String, CodingKey {
        case categoryId = "category_id", displayLabel = "display_label", displayName = "display_name"
        case name, netSpending = "net_spending", oneOff = "one_off", oneOffKey = "one_off_key"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.categoryId) else {
            throw DecodingError.keyNotFound(
                CodingKeys.categoryId,
                .init(codingPath: values.codingPath, debugDescription: "Required category_id is missing")
            )
        }
        categoryId = try values.decodeIfPresent(String.self, forKey: .categoryId)
        displayLabel = try values.decodeIfPresent(String.self, forKey: .displayLabel)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        netSpending = try values.decode(String.self, forKey: .netSpending)
        oneOff = try values.decodeBudgetOneOff(forKey: .oneOff)
        oneOffKey = try values.decodeIfPresent(String.self, forKey: .oneOffKey)
    }
}

struct BudgetAnalyticsMonthlyBudgetCategorySpendWire: Codable, Hashable, Sendable {
    let archived: Bool
    let categoryId: String?
    let colorHue: Int?
    let displayLabel: String?
    let displayName: String?
    let expenses: String
    let limit: Components.Schemas.BudgetAnalyticsMonthlyBudgetCategoryLimit?
    let name: String?
    let netSpending: String
    let oneOff: Bool
    let oneOffKey: String?
    let refunds: String

    private enum CodingKeys: String, CodingKey {
        case archived, categoryId = "category_id", colorHue = "color_hue", displayLabel = "display_label"
        case displayName = "display_name", expenses, limit, name, netSpending = "net_spending"
        case oneOff = "one_off", oneOffKey = "one_off_key", refunds
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        archived = try values.decode(Bool.self, forKey: .archived)
        categoryId = try values.decodeIfPresent(String.self, forKey: .categoryId)
        colorHue = try values.decodeIfPresent(Int.self, forKey: .colorHue)
        displayLabel = try values.decodeIfPresent(String.self, forKey: .displayLabel)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        expenses = try values.decode(String.self, forKey: .expenses)
        limit = try values.decodeIfPresent(Components.Schemas.BudgetAnalyticsMonthlyBudgetCategoryLimit.self, forKey: .limit)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        netSpending = try values.decode(String.self, forKey: .netSpending)
        oneOff = try values.decodeBudgetOneOff(forKey: .oneOff)
        oneOffKey = try values.decodeIfPresent(String.self, forKey: .oneOffKey)
        refunds = try values.decode(String.self, forKey: .refunds)
    }
}

private extension KeyedDecodingContainer {
    func decodeBudgetOneOff(forKey key: Key) throws -> Bool {
        guard contains(key) else { return false }
        if try decodeNil(forKey: key) {
            throw DecodingError.valueNotFound(
                Bool.self,
                .init(codingPath: codingPath + [key], debugDescription: "one_off must be a Boolean when present")
            )
        }
        return try decodeIfPresent(Bool.self, forKey: key) ?? false
    }
}
