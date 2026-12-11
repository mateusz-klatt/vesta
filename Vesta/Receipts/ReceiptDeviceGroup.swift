import Foundation

// Keep this seam independent of the generated iOS client. The optional group
// capability was added by Hestia 0.81 and uses a separate device-token route.
enum ReceiptDeviceGroupContract {
    static let version = "0.81.0"
    static let path = "/api/budget/receipts/device-token/group-detail"
    static let operationID = "getBudgetReceiptDeviceGroupDetail"

    static func isGroupID(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString.lowercased() == id }
}

struct ReceiptDeviceGroupReference: Codable, Hashable, Sendable {
    let id: String
    let version: Int
    let memberCount: Int

    var isValid: Bool { ReceiptDeviceGroupContract.isGroupID(id) && version > 0 && memberCount > 0 }

    private enum CodingKeys: String, CodingKey {
        case id = "group_id", version = "group_version", memberCount = "member_count"
    }
}

struct ReceiptDeviceGroupMember: Decodable, Equatable, Sendable, Identifiable {
    let id: String
    let shopName: String?
    let date: String?
    let amount: Decimal?
    let currency: String?

    private enum CodingKeys: String, CodingKey {
        case id = "receipt_id", displayShopName = "display_shop_name", rawShopName = "raw_shop_name"
        case receiptDate = "receipt_date", dueDate = "due_date", totalAmount = "total_amount"
        case kind = "receipt_kind", currency
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        let displayName = try values.decodeIfPresent(String.self, forKey: .displayShopName)
        let rawName = try values.decodeIfPresent(String.self, forKey: .rawShopName)
        shopName = [displayName, rawName].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let receiptDate = try values.decodeIfPresent(String.self, forKey: .receiptDate)
        let dueDate = try values.decodeIfPresent(String.self, forKey: .dueDate)
        date = [receiptDate, dueDate].compactMap { $0.flatMap(ReceiptDay.init(iso:))?.iso }.first
        let currencyValue = try values.decodeIfPresent(String.self, forKey: .currency)
        currency = currencyValue.flatMap { $0.wholeMatch(of: /[A-Z]{3}/) == nil ? nil : $0 }
        let rawAmount = try values.decodeIfPresent(String.self, forKey: .totalAmount)
        let total = rawAmount.flatMap(ReceiptConfirmLines.normalizeConfirmMoney)
            .flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
            .flatMap { $0 >= .zero ? $0 : nil }
        switch try values.decodeIfPresent(BudgetReceiptSummaryWire.ReceiptKindPayload.self, forKey: .kind) {
        case .purchase: amount = total
        case .refund: amount = total.map { -$0 }
        case .unknown, nil: amount = nil
        }
    }
}

/// Why the group sheet has nothing to show. A lost device credential closes the whole review instead.
enum ReceiptGroupFailure: Equatable, Sendable {
    case noAccess, empty, changed, disabled, rateLimited, unavailable

    init(_ error: ReceiptError) {
        switch error {
        case .forbidden: self = .noAccess
        case .notFound: self = .empty
        case .disabled: self = .disabled
        case .rateLimited: self = .rateLimited
        default: self = .unavailable
        }
    }

    var message: LocalizedStringResource? {
        switch self {
        case .noAccess: "You don’t have access to this receipt group."
        case .empty: "This group is empty or no longer exists."
        case .changed: "This group changed. Refresh the receipt list, then open it again."
        case .disabled: ReceiptError.disabled.message
        case .rateLimited: "Too many requests. Try again later."
        case .unavailable: nil
        }
    }

    /// Reading the same group again only helps when the request itself failed.
    var canRetry: Bool { self == .rateLimited || self == .unavailable }
}

struct ReceiptGroupTotal: Equatable, Sendable {
    let amount: Decimal
    let currency: String
}

struct ReceiptDeviceGroupDetail: Decodable, Equatable, Sendable {
    let group: ReceiptDeviceGroupReference
    let members: [ReceiptDeviceGroupMember]
    let evidence: ReceiptDeviceGroupMember?
    var linkedTransaction: Components.Schemas.BudgetReceiptLinkedTransaction?
    private var isPartial = false

    private enum CodingKeys: String, CodingKey {
        case group, members, evidence, linkedTransaction = "linked_transaction"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        group = try values.decode(ReceiptDeviceGroupReference.self, forKey: .group)
        members = try values.decode([ReceiptDeviceGroupMember].self, forKey: .members)
        evidence = try values.decodeIfPresent(ReceiptDeviceGroupMember.self, forKey: .evidence)
        linkedTransaction = try? values.decode(Components.Schemas.BudgetReceiptLinkedTransaction.self,
                                               forKey: .linkedTransaction)
    }

    var total: ReceiptGroupTotal? {
        guard !isPartial, let currency = members.first?.currency else { return nil }
        var amount = Decimal.zero
        for member in members {
            guard member.currency == currency, let memberAmount = member.amount else { return nil }
            amount += memberAmount
        }
        return ReceiptGroupTotal(amount: amount, currency: currency)
    }

    func validated(for reference: ReceiptDeviceGroupReference, selectedReceiptID: String) -> Self? {
        let memberIDs = Set(members.map(\.id))
        guard reference.isValid, group.isValid, group.id == reference.id, group.version == reference.version,
              group.memberCount <= reference.memberCount, members.count == group.memberCount,
              memberIDs.count == members.count, evidence.map({ !memberIDs.contains($0.id) }) != false,
              memberIDs.contains(selectedReceiptID) || evidence?.id == selectedReceiptID else { return nil }

        var result = self
        // The receipt marker counts memberships before Hestia filters the device read to visible receipts.
        if group.memberCount < reference.memberCount {
            result.isPartial = true
            result.linkedTransaction = nil
        }
        return result
    }
}
