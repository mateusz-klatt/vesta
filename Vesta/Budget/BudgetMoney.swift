import Foundation

/// The money on the selected accounts now. Every amount comes from hestia: Vesta never adds accounts up.
struct BudgetMoney: Equatable, Sendable {
    /// Whose account it is. hestia may add kinds later, so an unknown one keeps its own words.
    enum Holder: Hashable, Sendable {
        case joint
        case person(String)
        case other(String)

        /// hestia adds up people whose names differ only in case, so they share a group here too.
        var key: String {
            switch self {
            case .joint: "joint"
            case .person(let name): "person " + name.lowercased()
            case .other(let name): "other " + name
            }
        }
    }

    /// In the order in which Vesta shows them.
    enum Kind: CaseIterable, Sendable {
        case current, creditCard, savings, other
    }

    struct Account: Identifiable, Equatable, Sendable {
        /// hestia's own id. It never reaches the screen.
        let id: String
        let kind: Kind
        let bankName: String
        let product: String?
        let maskedSuffix: String?
        /// What is available, or what is owed on a credit card. Nil when hestia can't tell.
        let amount: Amount?
        /// The bank gave this card's balance, but no limit is set in its currency, so hestia can't tell what is owed.
        let lacksLimit: Bool
        /// Blocked by the bank, but not booked yet.
        let held: Amount?
        let fetchedAt: Date?
        let isStale: Bool
        let holder: Holder?

        var title: String {
            let name = [bankName, product].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return maskedSuffix.map { "\(name) …\($0)" } ?? name
        }
    }

    struct Amount: Hashable, Sendable {
        let value: Decimal
        let currency: String
    }

    /// The accounts of one holder within a section, with hestia's subtotal for each currency.
    struct Group: Identifiable, Equatable, Sendable {
        let holder: Holder?
        let totals: [Amount]
        let accounts: [Account]

        var id: String { holder?.key ?? "" }
    }

    struct Section: Identifiable, Equatable, Sendable {
        let kind: Kind
        let totals: [Amount]
        /// An account here has no amount, so the totals leave it out.
        let isIncomplete: Bool
        let groups: [Group]

        var id: Kind { kind }
        /// Without any holder there is nothing to tell the accounts apart by.
        var showsHolders: Bool { groups.contains { $0.holder != nil } }

        /// A subtotal of the only group, or of one account, would repeat the amount next to it.
        func showsSubtotal(of group: Group) -> Bool { groups.count > 1 && group.accounts.count > 1 }
    }

    let sections: [Section]
}

extension BudgetMoney {
    init(wire: Components.Schemas.BudgetAnalyticsMoney) throws {
        let accounts = try wire.accounts.map(Account.init(wire:))
        // In hestia's order. There are none before 0.110.0, or while no account has a holder.
        let holders = (wire.holders ?? []).map { (holder: $0.holder.map(Holder.init(wire:)), totals: $0.totals) }
        sections = try Kind.allCases.compactMap { kind in
            let members = accounts.filter { $0.kind == kind }
            guard !members.isEmpty else { return nil }
            var groups: [Group] = []
            for holder in holders.map(\.holder) + members.map(\.holder) {
                let own = members.filter { $0.holder?.key == holder?.key }
                guard !own.isEmpty, !groups.contains(where: { $0.holder?.key == holder?.key }) else { continue }
                let totals = holders.first { $0.holder?.key == holder?.key }?.totals ?? []
                groups.append(Group(holder: holder, totals: try Self.totals(totals, kind, for: own), accounts: own))
            }
            return Section(
                kind: kind, totals: try Self.totals(wire.totals, kind, for: members),
                isIncomplete: members.contains { $0.amount == nil }, groups: groups
            )
        }
    }

    /// hestia sends every currency for every kind of account. Only those that these accounts use belong here.
    private static func totals(
        _ wire: [BudgetAnalyticsMoneyWire.Total], _ kind: Kind, for accounts: [Account]
    ) throws -> [Amount] {
        let currencies = Set(accounts.compactMap(\.amount?.currency))
        return try wire.filter { currencies.contains($0.currency) }.map { total in
            let raw = switch kind {
            case .current: total.current
            case .creditCard: total.cardDebt
            case .savings: total.savings
            case .other: total.other
            }
            return Amount(value: try BudgetWire.decimal(raw), currency: total.currency)
        }
    }
}

private extension BudgetMoney.Holder {
    init(wire: BudgetAnalyticsMoneyWire.Holder) {
        self = switch wire.kind {
        case "joint": .joint
        case "person": .person(wire.name ?? "")
        default: .other(wire.name ?? wire.kind)
        }
    }
}

private extension BudgetMoney.Account {
    init(wire: BudgetAnalyticsMoneyWire.Account) throws {
        id = wire.accountId
        kind = switch wire.kind {
        case .current: .current
        case .creditCard: .creditCard
        case .savings: .savings
        case .other, .unknown: .other
        }
        bankName = wire.bankName
        product = wire.product
        maskedSuffix = wire.maskedSuffix
        func amount(_ raw: String?) throws -> BudgetMoney.Amount? {
            guard let raw, let currency = wire.currency else { return nil }
            return .init(value: try BudgetWire.decimal(raw), currency: currency)
        }
        self.amount = try amount(wire.kind == .creditCard ? wire.debt : wire.available)
        lacksLimit = wire.kind == .creditCard && wire.debt == nil && wire.available != nil
        held = try amount(wire.held).flatMap { $0.value.isZero ? nil : $0 }
        fetchedAt = wire.fetchedAt.map(Date.init(timeIntervalSince1970:))
        isStale = wire.status == .stale
        holder = wire.holder.map(BudgetMoney.Holder.init(wire:))
    }
}

/// This hestia has no balances for a phone. Before 0.109.0 it refuses the route it doesn't know with the same 403 as
/// a withdrawn permission, so here that status says nothing about access. The other budget reads still do.
struct BudgetMoneyNotOffered: Error {
    /// The first version that says whose account it is.
    static let contractVersion = "0.110.0"
}

/// Keeps the nullable fields that the generator drops, and reads only what Vesta shows.
struct BudgetAnalyticsMoneyWire: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable, CaseIterable, APIResponseStringEnum {
        case current, savings, creditCard = "credit_card", other, unknown
    }

    enum Status: String, Codable, Hashable, Sendable, CaseIterable, APIResponseStringEnum {
        case available, stale, unavailable, unknown
    }

    struct Holder: Codable, Hashable, Sendable {
        let kind: String
        let name: String?
    }

    struct Account: Codable, Hashable, Sendable {
        let accountId: String
        let kind: Kind
        let bankName: String
        let product: String?
        let maskedSuffix: String?
        let currency: String?
        let status: Status
        let available: String?
        let held: String?
        let debt: String?
        let fetchedAt: Double?
        let holder: Holder?

        private enum CodingKeys: String, CodingKey {
            case accountId = "account_id", kind, bankName = "bank_name", product, maskedSuffix = "masked_suffix"
            case currency, status, available, held, debt, fetchedAt = "fetched_at", holder
        }
    }

    struct Total: Codable, Hashable, Sendable {
        let currency: String
        let current: String
        let savings: String
        let other: String
        let cardDebt: String

        private enum CodingKeys: String, CodingKey {
            case currency, current, savings, other, cardDebt = "card_debt"
        }
    }

    struct HolderTotals: Codable, Hashable, Sendable {
        let holder: Holder?
        let totals: [Total]
    }

    let accounts: [Account]
    let totals: [Total]
    /// Omitted before 0.110.0.
    let holders: [HolderTotals]?
}
