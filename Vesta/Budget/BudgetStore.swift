import Foundation
import Observation
import OpenAPIRuntime

@MainActor
@Observable
final class BudgetStore {
    enum State: Equatable {
        case loading
        case loaded
        case unavailable
        case unauthorized
        case forbidden
        case failed
    }

    /// What the accounts hold now. Missing balances never hide the rest of the budget.
    enum Balances: Equatable {
        /// An earlier month, no accounts, or a hestia that doesn't offer them.
        case hidden
        case loading
        case failed
        case loaded(BudgetMoney)
    }

    /// Independent load state for each native analytics card so one failure leaves the others usable.
    enum SectionState<Value: Equatable & Sendable>: Equatable, Sendable {
        case idle
        case loading
        case loaded(Value)
        case failed(BudgetError)
    }

    private struct TransactionQuery: Equatable {
        let period: String
        let currency: String
        let categoryID: String?
        let limit: Int
    }

    private static let pageLimit = 50
    nonisolated static let warsawTimeZone = TimeZone(identifier: "Europe/Warsaw") ?? TimeZone(secondsFromGMT: 3600)!
    static let warsawCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = warsawTimeZone
        return calendar
    }()

    private let api: any BudgetAPI
    private let now: Date
    let access: BudgetAccess?
    private var generation = 0
    private var overviewRetryID = 0
    private var categoriesRetryID = 0
    private var chartsRetryID = 0
    private var activeTask: Task<Void, Never>?
    private var activeQuery: TransactionQuery?

    private(set) var isCleared = false
    private(set) var monthDate: Date
    private(set) var serverCurrentMonth: String?
    private(set) var currency: String?
    private(set) var availableCurrencies: [String] = []
    private(set) var categoryID: String?
    private(set) var overview: BudgetMonthly?
    private(set) var overviewState: SectionState<BudgetOverview> = .idle
    private(set) var categoriesState: SectionState<[BudgetCategoryDefinition]> = .idle
    private(set) var chartsState: SectionState<BudgetChartSeries?> = .idle
    private(set) var balances: Balances = .hidden

    var analyticsOverview: BudgetOverview? {
        if case .loaded(let value) = overviewState { return value }
        return nil
    }

    var categoryCatalog: [BudgetCategoryDefinition] {
        if case .loaded(let value) = categoriesState { return value }
        return []
    }

    var chartSeries: BudgetChartSeries? {
        if case .loaded(let value) = chartsState { return value }
        return nil
    }
    private(set) var transactions: [BudgetTransaction] = []
    private(set) var filteredTotal = 0
    private(set) var nextCursor: String?
    private(set) var dataAsOf: Date?
    private(set) var state: State = .loading
    private(set) var failure: BudgetError?
    private(set) var isLoading = false
    private(set) var isRefreshing = false
    private(set) var isLoadingMore = false

    var isDenied: Bool { state == .forbidden || state == .unauthorized }
    var isDelegatedReadOnly: Bool { access?.isDelegatedReadOnly == true }
    private var isTerminal: Bool { isCleared || isDenied }
    var period: String { Self.period(for: monthDate) }
    /// The last day of the shown month.
    var monthEnd: Date {
        Self.warsawCalendar.date(byAdding: DateComponents(month: 1, day: -1), to: monthDate) ?? monthDate
    }
    var maxPeriod: String { serverCurrentMonth ?? Self.period(for: now) }
    var canGoNext: Bool { period < maxPeriod }

    init(api: any BudgetAPI, access: BudgetAccess? = nil, now: Date = Date()) {
        self.api = api
        self.access = access
        self.now = now
        monthDate = Self.startOfMonth(for: now) ?? now
    }

    static func monthTitle(for date: Date, locale: Locale) -> String {
        format(date, .dateTime.month(.wide).year(), locale: locale)
    }

    /// Such as "Dec 2026".
    static func shortMonthTitle(for date: Date, locale: Locale) -> String {
        format(date, .dateTime.month(.abbreviated).year(), locale: locale)
    }

    /// A day without its year, such as "31 Dec".
    static func dayTitle(for date: Date, locale: Locale) -> String {
        format(date, .dateTime.day().month(.abbreviated), locale: locale)
    }

    private static func format(_ date: Date, _ style: Date.FormatStyle, locale: Locale) -> String {
        var style = style.locale(locale)
        style.calendar = warsawCalendar
        style.timeZone = warsawTimeZone
        return date.formatted(style)
    }

    func load() async {
        guard !isTerminal else { return }
        await reload(keepContent: false)
    }

    func refresh() async {
        guard !isTerminal else { return }
        await reload(keepContent: true)
    }

    func previousMonth() async {
        guard !isTerminal else { return }
        await moveMonth(by: -1)
    }

    func nextMonth() async {
        guard !isTerminal, canGoNext else { return }
        await moveMonth(by: 1)
    }

    func selectCurrency(_ value: String) async {
        guard !isTerminal, value != currency, availableCurrencies.contains(value) else { return }
        currency = value
        await reload(keepContent: false)
    }

    func selectCategory(_ value: String?) async {
        guard !isTerminal, value != categoryID else { return }
        categoryID = value
        transactions = []
        filteredTotal = 0
        await reload(keepContent: true)
    }

    func loadMore() async {
        guard !isTerminal, !isLoading, !isLoadingMore, state == .loaded,
              let cursor = nextCursor, let query = activeQuery else { return }
        // More rows leave the cards alone, so a card retry still in flight may finish.
        cancelWork(keepingCardRetries: true)
        let requestGeneration = generation
        isLoadingMore = true
        await runReservedTask(generation: requestGeneration) { [weak self] in
            await self?.performLoadMore(cursor: cursor, query: query, requestGeneration: requestGeneration)
        }
    }

    func clear() {
        isCleared = true
        cancelWork()
        wipeData()
        failure = nil
        state = .loading
        isLoading = false
        isRefreshing = false
        isLoadingMore = false
    }

    private func moveMonth(by offset: Int) async {
        guard let moved = Self.warsawCalendar.date(byAdding: .month, value: offset, to: monthDate) else { return }
        if offset > 0, Self.period(for: moved) > maxPeriod { return }
        monthDate = moved
        await reload(keepContent: false)
    }

    private func reload(keepContent: Bool) async {
        guard !isTerminal else { return }
        // Reserve the reload synchronously before yielding so a queued loadMore()
        // cannot observe the old cursor or cancel this reload.
        cancelWork()
        let requestGeneration = generation
        isLoading = true
        isRefreshing = keepContent && overview != nil
        isLoadingMore = false
        nextCursor = nil
        activeQuery = nil
        if !keepContent {
            overview = nil
            overviewState = .idle
            categoriesState = .idle
            chartsState = .idle
            balances = .hidden
            transactions = []
            filteredTotal = 0
            dataAsOf = nil
            availableCurrencies = []
            state = .loading
            failure = nil
        }
        await runReservedTask(generation: requestGeneration) { [weak self] in
            await self?.performReload(requestGeneration: requestGeneration, keepContent: keepContent)
        }
    }

    private func runReservedTask(
        generation requestGeneration: Int,
        _ work: @escaping @MainActor () async -> Void
    ) async {
        guard !isTerminal, requestGeneration == generation else { return }
        let task = Task { @MainActor in
            await work()
        }
        activeTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if generation == requestGeneration {
            activeTask = nil
        }
    }

    private func cancelWork(keepingCardRetries: Bool = false) {
        generation += 1
        if !keepingCardRetries { cancelCardRetries() }
        activeTask?.cancel()
        activeTask = nil
    }

    private func cancelCardRetries() {
        overviewRetryID += 1
        categoriesRetryID += 1
        chartsRetryID += 1
    }

    /// A load that ended early no longer fills the cards: offer a retry instead of an endless spinner.
    private func settleLoadingCards() {
        if overviewState == .loading { overviewState = .failed(.failed) }
        if categoriesState == .loading { categoriesState = .failed(.failed) }
        if chartsState == .loading { chartsState = .failed(.failed) }
        if balances == .loading { balances = .failed }
        // A refresh clears the query first. The cards still belong to the month on screen, so their retries need it.
        if activeQuery == nil, let overview {
            activeQuery = TransactionQuery(
                period: Self.validPeriod(overview.period) ?? period, currency: overview.currency,
                categoryID: categoryID, limit: Self.pageLimit
            )
        }
    }

    private func wipeData() {
        overview = nil
        overviewState = .idle
        categoriesState = .idle
        chartsState = .idle
        balances = .hidden
        transactions = []
        filteredTotal = 0
        nextCursor = nil
        activeQuery = nil
        dataAsOf = nil
        availableCurrencies = []
        currency = nil
        categoryID = nil
        serverCurrentMonth = nil
    }

    private func performReload(requestGeneration: Int, keepContent: Bool) async {
        guard !isTerminal, requestGeneration == generation else { return }
        let requestedPeriod = period
        let requestedCurrency = currency
        let requestedCategory = categoryID
        do {
            let monthlyResult = try await api.monthlyBudget(period: requestedPeriod, currency: requestedCurrency)
            guard !isTerminal, requestGeneration == generation else { return }
            let resolvedPeriod = Self.validPeriod(monthlyResult.period) ?? requestedPeriod
            let resolvedCurrency = monthlyResult.currency
            let query = TransactionQuery(
                period: resolvedPeriod, currency: resolvedCurrency,
                categoryID: requestedCategory, limit: Self.pageLimit
            )
            let pageResult = try await api.transactions(
                period: query.period, currency: query.currency,
                categoryID: query.categoryID, cursor: nil, limit: query.limit
            )
            guard !isTerminal, requestGeneration == generation else { return }
            let isCurrentMonth = query.period == (Self.validPeriod(monthlyResult.currentMonth) ?? maxPeriod)
            applyLoaded(monthly: monthlyResult, page: pageResult, resolvedPeriod: resolvedPeriod, query: query)
            if !keepContent {
                overviewState = .loading
                categoriesState = .loading
                chartsState = .loading
                balances = isCurrentMonth ? .loading : .hidden
            }
            let native = try await loadNativeAnalytics(
                period: query.period, currency: query.currency, currentMonth: monthlyResult.currentMonth
            )
            guard !isTerminal, requestGeneration == generation else { return }
            apply(native)
            isLoading = false
            isRefreshing = false
        } catch {
            guard !isTerminal, requestGeneration == generation else { return }
            isLoading = false
            isRefreshing = false
            settleLoadingCards()
            if Self.isCancellation(error) { return }
            publish(BudgetError.wrap(error))
        }
    }

    private struct NativeAnalytics {
        let overview: SectionState<BudgetOverview>
        let categories: SectionState<[BudgetCategoryDefinition]>
        let charts: SectionState<BudgetChartSeries?>
        let balances: Balances
    }

    private func loadNativeAnalytics(period: String, currency: String, currentMonth: String?) async throws -> NativeAnalytics {
        let isCurrentMonth = period == Self.validPeriod(currentMonth) ?? maxPeriod
        async let overview = loadSection { try await self.api.overview(period: period, currency: currency) }
        async let categories = loadSection { try await self.api.categories() }
        async let charts = loadSection { try await self.api.charts(period: period, currency: currency, history: 6) }
        async let balances = loadBalances(isCurrentMonth: isCurrentMonth)
        return try await NativeAnalytics(overview: overview, categories: categories, charts: charts, balances: balances)
    }

    private func loadSection<Value: Equatable & Sendable>(
        _ fetch: () async throws -> Value
    ) async throws -> SectionState<Value> {
        do {
            return .loaded(try await fetch())
        } catch where Self.isCancellation(error) {
            throw error
        } catch {
            let wrapped = BudgetError.wrap(error)
            if Self.isAuthDenial(wrapped) { throw wrapped }
            return .failed(wrapped)
        }
    }

    private func loadBalances(isCurrentMonth: Bool) async throws -> Balances {
        guard isCurrentMonth else { return .hidden }
        do {
            guard let money = try await api.money(), !money.sections.isEmpty else { return .hidden }
            return .loaded(money)
        } catch where Self.isCancellation(error) {
            // The whole load was given up, which says nothing about the balances.
            throw error
        } catch {
            return .failed
        }
    }

    private func apply(_ native: NativeAnalytics) {
        overviewState = native.overview
        categoriesState = native.categories
        chartsState = native.charts
        balances = native.balances
    }

    // A reload fills every card itself, so the card retries wait until none is running.
    func retryOverview() async {
        guard !isTerminal, !isLoading, let query = activeQuery, overviewState != .loading else { return }
        overviewRetryID += 1
        let token = overviewRetryID
        overviewState = .loading
        do {
            let result = try await loadSection { try await self.api.overview(period: query.period, currency: query.currency) }
            guard !isTerminal, overviewRetryID == token else { return }
            overviewState = result
        } catch {
            guard !isTerminal, overviewRetryID == token else { return }
            if Self.isCancellation(error) {
                overviewState = .failed(.failed)
                return
            }
            publish(BudgetError.wrap(error))
        }
    }

    func retryCategories() async {
        guard !isTerminal, !isLoading, activeQuery != nil, categoriesState != .loading else { return }
        categoriesRetryID += 1
        let token = categoriesRetryID
        categoriesState = .loading
        do {
            let result = try await loadSection { try await self.api.categories() }
            guard !isTerminal, categoriesRetryID == token else { return }
            categoriesState = result
        } catch {
            guard !isTerminal, categoriesRetryID == token else { return }
            if Self.isCancellation(error) {
                categoriesState = .failed(.failed)
                return
            }
            publish(BudgetError.wrap(error))
        }
    }

    func retryCharts() async {
        guard !isTerminal, !isLoading, let query = activeQuery, chartsState != .loading else { return }
        chartsRetryID += 1
        let token = chartsRetryID
        chartsState = .loading
        do {
            let result = try await loadSection {
                try await self.api.charts(period: query.period, currency: query.currency, history: 6)
            }
            guard !isTerminal, chartsRetryID == token else { return }
            chartsState = result
        } catch {
            guard !isTerminal, chartsRetryID == token else { return }
            if Self.isCancellation(error) {
                chartsState = .failed(.failed)
                return
            }
            publish(BudgetError.wrap(error))
        }
    }

    private static func isAuthDenial(_ error: BudgetError) -> Bool {
        switch error {
        case .unauthorized, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken, .forbidden: true
        case .unavailable, .staleCursor, .failed: false
        }
    }

    private func performLoadMore(cursor: String, query: TransactionQuery, requestGeneration: Int) async {
        guard !isTerminal, requestGeneration == generation else { return }
        do {
            let page = try await api.transactions(
                period: query.period, currency: query.currency, categoryID: query.categoryID,
                cursor: cursor, limit: query.limit
            )
            guard !isTerminal, requestGeneration == generation else { return }
            var ids = Set(transactions.map(\.id))
            transactions.append(contentsOf: page.transactions.filter { ids.insert($0.id).inserted })
            filteredTotal = page.filteredTotal
            nextCursor = page.nextCursor
            isLoadingMore = false
        } catch {
            guard !isTerminal, requestGeneration == generation else { return }
            if Self.isCancellation(error) {
                isLoadingMore = false
                return
            }
            let wrapped = BudgetError.wrap(error)
            guard wrapped == .staleCursor else {
                isLoadingMore = false
                publish(wrapped)
                return
            }
            // Snapshot changed between pages; refresh overview together with page 0
            // using the exact same filters so summary, rows and freshness stay coherent.
            nextCursor = nil
            do {
                let monthlyResult = try await api.monthlyBudget(period: query.period, currency: query.currency)
                guard !isTerminal, requestGeneration == generation else { return }
                let resolvedPeriod = Self.validPeriod(monthlyResult.period) ?? query.period
                let refreshedQuery = TransactionQuery(
                    period: resolvedPeriod, currency: monthlyResult.currency,
                    categoryID: query.categoryID, limit: query.limit
                )
                let restarted = try await api.transactions(
                    period: refreshedQuery.period, currency: refreshedQuery.currency,
                    categoryID: refreshedQuery.categoryID, cursor: nil, limit: refreshedQuery.limit
                )
                guard !isTerminal, requestGeneration == generation else { return }
                let native = try await loadNativeAnalytics(
                    period: refreshedQuery.period, currency: refreshedQuery.currency, currentMonth: monthlyResult.currentMonth
                )
                guard !isTerminal, requestGeneration == generation else { return }
                cancelCardRetries()
                apply(native)
                applyLoaded(monthly: monthlyResult, page: restarted, resolvedPeriod: resolvedPeriod, query: refreshedQuery)
                isLoadingMore = false
            } catch {
                guard !isTerminal, requestGeneration == generation else { return }
                isLoadingMore = false
                if Self.isCancellation(error) { return }
                publish(BudgetError.wrap(error))
            }
        }
    }

    private func applyLoaded(
        monthly: BudgetMonthly,
        page: BudgetTransactionPage,
        resolvedPeriod: String,
        query: TransactionQuery
    ) {
        if let currentMonth = Self.validPeriod(monthly.currentMonth) {
            serverCurrentMonth = currentMonth
        }
        if let resolvedDate = Self.date(forPeriod: resolvedPeriod) {
            monthDate = resolvedDate
        }
        overview = monthly
        currency = monthly.currency
        availableCurrencies = monthly.availableCurrencies
        transactions = page.transactions
        filteredTotal = page.filteredTotal
        nextCursor = page.nextCursor
        activeQuery = query
        dataAsOf = monthly.ledgerAsOf
        state = .loaded
        failure = nil
    }

    private func publish(_ error: BudgetError) {
        failure = error
        switch error {
        case .unauthorized, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken:
            cancelWork()
            wipeData()
            state = .unauthorized
        case .forbidden:
            cancelWork()
            wipeData()
            state = .forbidden
        case .unavailable:
            state = .unavailable
        case .staleCursor, .failed:
            state = .failed
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        if let client = error as? ClientError { return isCancellation(client.underlyingError) }
        return false
    }

    private static func startOfMonth(for date: Date) -> Date? {
        let components = warsawCalendar.dateComponents([.year, .month], from: date)
        return warsawCalendar.date(from: components)
    }

    private static func validPeriod(_ raw: String?) -> String? {
        guard let raw, date(forPeriod: raw) != nil else { return nil }
        return raw
    }

    private static func date(forPeriod period: String) -> Date? {
        let parts = period.split(separator: "-")
        guard parts.count == 2,
              parts[0].count == 4, parts[1].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]),
              (1...12).contains(month)
        else { return nil }
        var components = DateComponents()
        components.calendar = warsawCalendar
        components.timeZone = warsawTimeZone
        components.year = year
        components.month = month
        components.day = 1
        return warsawCalendar.date(from: components)
    }

    private static func period(for date: Date) -> String {
        let components = warsawCalendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
    }
}
