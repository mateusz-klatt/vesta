import Foundation

protocol APIResponseStringEnum: RawRepresentable, Decodable where RawValue == String {
    static var unknown: Self { get }
}

extension APIResponseStringEnum {
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .unknown
    }
}

// Keep the nullable fields the generator drops from the verbatim confirm schema.
struct ReceiptConfirmRequestWire: Codable, Hashable, Sendable {
    enum PaymentMethodPayload: String, Codable, Hashable, Sendable { case card, blik, cash, mixed, unknown }
    enum ReceiptKindPayload: String, Codable, Hashable, Sendable { case purchase, refund }

    enum Link: Codable, Hashable, Sendable {
        case candidate(Components.Schemas.BudgetReceiptLinkRequest)
        case transaction(Components.Schemas.BudgetReceiptManualLinkRequest)

        var accountId: String? { candidateValue?.accountId }
        var candidateToken: String? { candidateValue?.candidateToken }
        var entryReference: String? { candidateValue?.entryReference }
        var transactionId: String? {
            guard case .transaction(let link) = self else { return nil }
            return link.transactionId
        }

        private var candidateValue: Components.Schemas.BudgetReceiptLinkRequest? {
            guard case .candidate(let link) = self else { return nil }
            return link
        }

        init(accountId: String, candidateToken: String, entryReference: String) {
            self = .candidate(.init(accountId: accountId, candidateToken: candidateToken, entryReference: entryReference))
        }

        private enum CodingKeys: String, CodingKey { case transactionId = "transaction_id" }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.transactionId) {
                self = .transaction(try .init(from: decoder))
            } else {
                self = .candidate(try .init(from: decoder))
            }
        }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case .candidate(let link): try link.encode(to: encoder)
            case .transaction(let link): try link.encode(to: encoder)
            }
        }
    }

    var currency: String
    var expectedVersion: Int
    var lines: [Components.Schemas.BudgetReceiptLineInput]? = nil
    var link: Link? = nil
    var paymentMethod: PaymentMethodPayload
    var rawNip: String? = nil
    var rawShopName: String? = nil
    var receiptDate: String
    var receiptId: String
    var receiptKind: ReceiptKindPayload
    var receiptTime: String? = nil
    var totalAmount: String

    private enum CodingKeys: String, CodingKey {
        case currency, expectedVersion = "expected_version", lines, link, paymentMethod = "payment_method"
        case rawNip = "raw_nip", rawShopName = "raw_shop_name", receiptDate = "receipt_date", receiptId = "receipt_id"
        case receiptKind = "receipt_kind", receiptTime = "receipt_time", totalAmount = "total_amount"
    }
}

enum ReceiptTransactionSort: String, Codable, Hashable, Sendable {
    case date, amount
}

struct BudgetReceiptTransactionSearchRequestWire: Codable, Hashable, Sendable {
    var receiptId: String
    var accountId: String? = nil
    var amountMin: String? = nil
    var amountMax: String? = nil
    var currency: String? = nil
    var cursor: String? = nil
    var dateFrom: String? = nil
    var dateTo: String? = nil
    var includeLinked: Bool? = nil
    var limit: Int? = nil
    var query: String? = nil
    var receiptDate: String? = nil
    var sort: ReceiptTransactionSort? = nil
    var totalAmount: String? = nil
    var wide: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case receiptId = "receipt_id", accountId = "account_id", amountMin = "amount_min", amountMax = "amount_max"
        case currency, cursor, dateFrom = "date_from", dateTo = "date_to", includeLinked = "include_linked", limit, query
        case receiptDate = "receipt_date", sort, totalAmount = "total_amount", wide
    }
}

struct BudgetReceiptTransactionSearchResultWire: Codable, Hashable, Sendable {
    let items: [Components.Schemas.BudgetReceiptTransactionSearchItem]
    let nextCursor: String?

    init(items: [Components.Schemas.BudgetReceiptTransactionSearchItem], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }

    private enum CodingKeys: String, CodingKey { case items, nextCursor = "next_cursor" }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        items = try values.decode([Components.Schemas.BudgetReceiptTransactionSearchItem].self, forKey: .items)
        nextCursor = try values.decode(String?.self, forKey: .nextCursor)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(items, forKey: .items)
        try values.encode(nextCursor, forKey: .nextCursor)
    }
}

struct ReceiptTransactionLink: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case receipt, group, transfer, unknown
    }

    let kind: Kind
    var rawShopName: String? = nil
    var receiptDate: String? = nil
    var evidence: Components.Schemas.BudgetReceiptTransactionEvidenceAction? = nil

    private enum CodingKeys: String, CodingKey {
        case kind, rawShopName = "raw_shop_name", receiptDate = "receipt_date", evidence
    }
}

extension ReceiptTransactionLink {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(Kind.self, forKey: .kind)
        guard kind == .receipt else { return }
        rawShopName = try values.decodeIfPresent(String.self, forKey: .rawShopName)
        receiptDate = try values.decodeIfPresent(String.self, forKey: .receiptDate)
        evidence = try values.decodeIfPresent(Components.Schemas.BudgetReceiptTransactionEvidenceAction.self,
                                              forKey: .evidence)
    }
}

struct BudgetReceiptTransactionSearchItemWire: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let date: String?
    let amount: String
    let amountDelta: String?
    let includesFee: Bool
    let currency: String
    let accountLabel: String
    let counterparty: String?
    let title: String?
    let dateDeltaDays: Int?
    let linkedTo: ReceiptTransactionLink?

    init(id: String, date: String? = nil, amount: String, amountDelta: String? = nil, includesFee: Bool = false,
         currency: String, accountLabel: String, counterparty: String? = nil, title: String? = nil,
         dateDeltaDays: Int? = nil, linkedTo: ReceiptTransactionLink? = nil) {
        self.id = id
        self.date = date
        self.amount = amount
        self.amountDelta = amountDelta
        self.includesFee = includesFee
        self.currency = currency
        self.accountLabel = accountLabel
        self.counterparty = counterparty
        self.title = title
        self.dateDeltaDays = dateDeltaDays
        self.linkedTo = linkedTo
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, amount, amountDelta = "amount_delta", includesFee = "includes_fee", currency
        case accountLabel = "account_label", counterparty, title
        case dateDeltaDays = "date_delta_days", linkedTo = "linked_to"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        date = try values.decode(String?.self, forKey: .date)
        amount = try values.decode(String.self, forKey: .amount)
        amountDelta = try values.decode(String?.self, forKey: .amountDelta)
        includesFee = try values.decode(Bool.self, forKey: .includesFee)
        currency = try values.decode(String.self, forKey: .currency)
        accountLabel = try values.decode(String.self, forKey: .accountLabel)
        counterparty = try values.decode(String?.self, forKey: .counterparty)
        title = try values.decode(String?.self, forKey: .title)
        dateDeltaDays = try values.decodeIfPresent(Int.self, forKey: .dateDeltaDays)
        linkedTo = try values.decodeIfPresent(ReceiptTransactionLink.self, forKey: .linkedTo)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(date, forKey: .date)
        try values.encode(amount, forKey: .amount)
        try values.encode(amountDelta, forKey: .amountDelta)
        try values.encode(includesFee, forKey: .includesFee)
        try values.encode(currency, forKey: .currency)
        try values.encode(accountLabel, forKey: .accountLabel)
        try values.encode(counterparty, forKey: .counterparty)
        try values.encode(title, forKey: .title)
        try values.encodeIfPresent(dateDeltaDays, forKey: .dateDeltaDays)
        try values.encodeIfPresent(linkedTo, forKey: .linkedTo)
    }
}

struct BudgetReceiptListRequestWire: Codable, Hashable, Sendable {
    var cursor: String?
    var documentKind: String?
    var evidence: String
    var limit: Int
    var linked: Bool?
    var month: String?
    var status: String?
    var statuses: [String]?

    init(cursor: String? = nil, documentKind: String? = nil, evidence: String = "exclude", limit: Int = 200,
         linked: Bool? = nil, month: String? = nil, status: String? = nil, statuses: [String]? = nil) {
        self.cursor = cursor
        self.documentKind = documentKind
        self.evidence = evidence
        self.limit = limit
        self.linked = linked
        self.month = month
        self.status = status
        self.statuses = statuses
    }

    private enum CodingKeys: String, CodingKey {
        case cursor, documentKind = "document_kind", evidence, limit, linked, month, status, statuses
    }
}

struct BudgetReceiptListResultWire: Codable, Hashable, Sendable {
    var receipts: [Components.Schemas.BudgetReceiptSummary]
    var nextCursor: String?

    init(receipts: [Components.Schemas.BudgetReceiptSummary], nextCursor: String? = nil) {
        self.receipts = receipts
        self.nextCursor = nextCursor
    }

    private enum CodingKeys: String, CodingKey { case receipts, nextCursor = "next_cursor" }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        receipts = try values.decode([Components.Schemas.BudgetReceiptSummary].self, forKey: .receipts)
        nextCursor = try values.decode(String?.self, forKey: .nextCursor)
    }
}

struct BudgetReceiptDetailResultWire: Codable, Hashable, Sendable {
    var receipt: Components.Schemas.BudgetReceiptDetail
    var candidates: [Components.Schemas.BudgetReceiptCandidate]?
    var evidenceTarget: Components.Schemas.BudgetReceiptEvidenceTarget?

    init(
        receipt: Components.Schemas.BudgetReceiptDetail,
        candidates: [Components.Schemas.BudgetReceiptCandidate]? = nil,
        evidenceTarget: Components.Schemas.BudgetReceiptEvidenceTarget? = nil
    ) {
        self.receipt = receipt
        self.candidates = candidates
        self.evidenceTarget = evidenceTarget
    }

    private enum CodingKeys: String, CodingKey { case receipt, candidates, evidenceTarget = "evidence_target" }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        receipt = try values.decode(Components.Schemas.BudgetReceiptDetail.self, forKey: .receipt)
        candidates = try values.decodeIfPresent([Components.Schemas.BudgetReceiptCandidate].self, forKey: .candidates)
        evidenceTarget = try values.decodeIfPresent(Components.Schemas.BudgetReceiptEvidenceTarget.self, forKey: .evidenceTarget)
    }
}

// Preserve the nullable merchant name that the generator drops from the verbatim schema.
struct BudgetReceiptEvidenceTargetWire: Codable, Hashable, Sendable {
    let receiptId: String
    let version: Int
    let rawShopName: String?
    let receiptDate: String

    init(receiptId: String, version: Int, rawShopName: String?, receiptDate: String) {
        self.receiptId = receiptId
        self.version = version
        self.rawShopName = rawShopName
        self.receiptDate = receiptDate
    }

    private enum CodingKeys: String, CodingKey {
        case receiptId = "receipt_id", version, rawShopName = "raw_shop_name", receiptDate = "receipt_date"
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(receiptId, forKey: .receiptId)
        try values.encode(version, forKey: .version)
        try values.encode(rawShopName, forKey: .rawShopName)
        try values.encode(receiptDate, forKey: .receiptDate)
    }
}

struct ReceiptCandidateWire: Codable, Hashable, Sendable {
    enum CreditDebitIndicatorPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case DBIT, CRDT, unknown
    }
    enum MatchStrengthPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case id, nip, distinctive, generic, none, medium, strong, weak, ambiguous, unknown
    }
    enum MatchRule: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case roundedUp = "rounded_up", unknown
    }

    var accountId: String
    var accountLabel: String?
    var amount: String
    var bookingDate: String?
    var candidateToken: String
    var counterparty: String?
    var creditDebitIndicator: CreditDebitIndicatorPayload
    var currency: String
    var dateDistance: Int
    var entryReference: String
    var fx: Components.Schemas.BudgetReceiptFx?
    var matchRule: MatchRule?
    var matchStrength: MatchStrengthPayload
    var merchantTokenHit: Bool
    var title: String?
    var transactionDate: String?
    var valueDate: String?

    var displayAmount: String {
        guard creditDebitIndicator == .unknown else { return amount }
        return String(amount.drop(while: { $0 == "+" || $0 == "-" || $0 == "−" }))
    }

    init(accountId: String, entryReference: String, amount: String = "12.34", currency: String = "PLN",
         creditDebitIndicator: CreditDebitIndicatorPayload = .DBIT, transactionDate: String? = "2026-11-22",
         bookingDate: String? = "2026-11-22", valueDate: String? = nil, merchantTokenHit: Bool = true,
         matchStrength: MatchStrengthPayload = .none, dateDistance: Int = 0, candidateToken: String = "candidate-token",
         fx: Components.Schemas.BudgetReceiptFx? = nil, matchRule: MatchRule? = nil,
         accountLabel: String? = nil, counterparty: String? = nil, title: String? = nil) {
        self.accountId = accountId
        self.accountLabel = Self.validatedAccountLabel(accountLabel)
        self.amount = amount
        self.bookingDate = bookingDate
        self.candidateToken = candidateToken
        self.counterparty = counterparty
        self.creditDebitIndicator = creditDebitIndicator
        self.currency = currency
        self.dateDistance = dateDistance
        self.entryReference = entryReference
        self.fx = fx
        self.matchRule = matchRule
        self.matchStrength = matchStrength
        self.merchantTokenHit = merchantTokenHit
        self.title = title
        self.transactionDate = transactionDate
        self.valueDate = valueDate
    }

    private enum CodingKeys: String, CodingKey {
        case accountId = "account_id", accountLabel = "account_label", amount, bookingDate = "booking_date"
        case candidateToken = "candidate_token", counterparty, creditDebitIndicator = "credit_debit_indicator", currency
        case dateDistance = "date_distance", entryReference = "entry_reference", fx, matchRule = "match_rule"
        case matchStrength = "match_strength", merchantTokenHit = "merchant_token_hit"
        case title, transactionDate = "transaction_date", valueDate = "value_date"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try values.decode(String.self, forKey: .accountId)
        accountLabel = Self.validatedAccountLabel(try? values.decodeIfPresent(String.self, forKey: .accountLabel))
        amount = try values.decode(String.self, forKey: .amount)
        bookingDate = try values.decodeIfPresent(String.self, forKey: .bookingDate)
        candidateToken = try values.decode(String.self, forKey: .candidateToken)
        counterparty = try? values.decodeIfPresent(String.self, forKey: .counterparty)
        creditDebitIndicator = try values.decode(CreditDebitIndicatorPayload.self, forKey: .creditDebitIndicator)
        currency = try values.decode(String.self, forKey: .currency)
        dateDistance = try values.decode(Int.self, forKey: .dateDistance)
        entryReference = try values.decode(String.self, forKey: .entryReference)
        fx = try values.decodeIfPresent(Components.Schemas.BudgetReceiptFx.self, forKey: .fx)
        matchRule = try values.decodeIfPresent(MatchRule.self, forKey: .matchRule)
        matchStrength = try values.decodeIfPresent(MatchStrengthPayload.self, forKey: .matchStrength) ?? .none
        merchantTokenHit = try values.decode(Bool.self, forKey: .merchantTokenHit)
        title = try? values.decodeIfPresent(String.self, forKey: .title)
        transactionDate = try values.decodeIfPresent(String.self, forKey: .transactionDate)
        valueDate = try values.decodeIfPresent(String.self, forKey: .valueDate)
    }

    /// Keeps only a masked four-digit suffix (`•• NNNN`); anything else counts as absent.
    static func validatedAccountLabel(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count == 11 else { return nil }
        let scalars = raw.unicodeScalars
        guard scalars.starts(with: "\u{2022}\u{2022} ".unicodeScalars),
              scalars.dropFirst(3).allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else { return nil }
        return raw
    }
}

struct ReceiptFXWire: Codable, Hashable, Sendable {
    enum Source: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case bankOriginal = "bank_original", bankRemittance = "bank_remittance"
        case receiptCharged = "receipt_charged", nbp, unknown
    }

    struct Quote: Codable, Hashable, Sendable {
        let rate: String
        let unitCurrency: String
        let publicationDate: String
        let tableNumber: String
        let estimatedAmount: String
        let difference: String

        private enum CodingKeys: String, CodingKey {
            case rate, unitCurrency = "unit_currency", publicationDate = "publication_date"
            case tableNumber = "table_number", estimatedAmount = "estimated_amount", difference
        }
    }

    struct StatedRate: Codable, Hashable, Sendable {
        enum Source: String, Codable, Hashable, Sendable, APIResponseStringEnum {
            case bankOriginal = "bank_original", bankRemittance = "bank_remittance"
            case receiptCharged = "receipt_charged", unknown
        }

        let source: Source
        let rate: String
        let unitCurrency: String
        let counterCurrency: String

        private enum CodingKeys: String, CodingKey {
            case source, rate, unitCurrency = "unit_currency", counterCurrency = "counter_currency"
        }
    }

    struct Fee: Codable, Hashable, Sendable {
        let amount: String
        let currency: String
    }

    let source: Source
    let receiptAmount: String
    let receiptCurrency: String
    let bookedAmount: String
    let bookedCurrency: String
    let impliedRate: String
    let quote: Quote?
    let statedRate: StatedRate?
    let explicitFee: Fee?
    let conflicting: Bool

    private enum CodingKeys: String, CodingKey {
        case source, receiptAmount = "receipt_amount", receiptCurrency = "receipt_currency"
        case bookedAmount = "booked_amount", bookedCurrency = "booked_currency", impliedRate = "implied_rate"
        case quote, statedRate = "stated_rate", explicitFee = "explicit_fee", conflicting
    }
}

struct ReceiptLineWire: Codable, Hashable, Sendable {
    enum LineKindPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case item, deposit, basketDiscount = "basket_discount", other, unknown
    }
    enum PtuCodePayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case A, B, C, D, E, F, G, unknown
    }

    var discountAmount: String
    var grossLineTotal: String
    var lineKind: LineKindPayload
    var lineNo: Int
    var netLineTotal: String
    var ptuCode: PtuCodePayload?
    var quantity: String
    var rawName: String
    var rawNameKey: String
    var rawUnit: String?
    var unitPriceRaw: String?

    init(discountAmount: String = "0", grossLineTotal: String = "12.34", lineKind: LineKindPayload = .item,
         lineNo: Int = 1, netLineTotal: String = "12.34", ptuCode: PtuCodePayload? = nil,
         quantity: String = "1", rawName: String = "Item", rawNameKey: String = "item",
         rawUnit: String? = nil, unitPriceRaw: String? = "12.34") {
        self.discountAmount = discountAmount
        self.grossLineTotal = grossLineTotal
        self.lineKind = lineKind
        self.lineNo = lineNo
        self.netLineTotal = netLineTotal
        self.ptuCode = ptuCode
        self.quantity = quantity
        self.rawName = rawName
        self.rawNameKey = rawNameKey
        self.rawUnit = rawUnit
        self.unitPriceRaw = unitPriceRaw
    }

    private enum CodingKeys: String, CodingKey {
        case discountAmount = "discount_amount", grossLineTotal = "gross_line_total", lineKind = "line_kind"
        case lineNo = "line_no", netLineTotal = "net_line_total", ptuCode = "ptu_code", quantity
        case rawName = "raw_name", rawNameKey = "raw_name_key", rawUnit = "raw_unit", unitPriceRaw = "unit_price_raw"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        discountAmount = try values.decode(String.self, forKey: .discountAmount)
        grossLineTotal = try values.decode(String.self, forKey: .grossLineTotal)
        lineKind = try values.decode(LineKindPayload.self, forKey: .lineKind)
        lineNo = try values.decode(Int.self, forKey: .lineNo)
        netLineTotal = try values.decode(String.self, forKey: .netLineTotal)
        ptuCode = try values.decodeIfPresent(PtuCodePayload.self, forKey: .ptuCode)
        quantity = try values.decode(String.self, forKey: .quantity)
        rawName = try values.decode(String.self, forKey: .rawName)
        rawNameKey = try values.decode(String.self, forKey: .rawNameKey)
        rawUnit = try values.decodeIfPresent(String.self, forKey: .rawUnit)
        unitPriceRaw = try values.decodeIfPresent(String.self, forKey: .unitPriceRaw)
    }
}

// Keep the required nullable fields in the verbatim linked transaction schema.
struct BudgetReceiptLinkedTransactionWire: Codable, Hashable, Sendable {
    let accountLabel: String
    let bookingDate: String?
    let amount: String?
    let currency: String?

    init(accountLabel: String, bookingDate: String?, amount: String?, currency: String?) {
        self.accountLabel = accountLabel
        self.bookingDate = bookingDate
        self.amount = amount
        self.currency = currency
    }

    private enum CodingKeys: String, CodingKey {
        case accountLabel = "account_label", bookingDate = "booking_date", amount, currency
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accountLabel = try values.decode(String.self, forKey: .accountLabel)
        bookingDate = try values.decode(String?.self, forKey: .bookingDate)
        amount = try values.decode(String?.self, forKey: .amount)
        currency = try values.decode(String?.self, forKey: .currency)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(accountLabel, forKey: .accountLabel)
        try values.encode(bookingDate, forKey: .bookingDate)
        try values.encode(amount, forKey: .amount)
        try values.encode(currency, forKey: .currency)
    }
}

struct BudgetAnalyticsTransactionReceiptWire: Codable, Hashable, Sendable {
    enum Status: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case confirmed, needsReview = "needs_review", unknown
    }

    let receiptId: String
    let shopName: String?
    let total: String?
    let currency: String?
    let status: Status

    private enum CodingKeys: String, CodingKey {
        case receiptId = "receipt_id", shopName = "shop_name", total, currency, status
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        receiptId = try values.decode(String.self, forKey: .receiptId)
        shopName = try values.decode(String?.self, forKey: .shopName)
        total = try values.decode(String?.self, forKey: .total)
        currency = try values.decode(String?.self, forKey: .currency)
        status = try values.decode(Status.self, forKey: .status)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(receiptId, forKey: .receiptId)
        try values.encode(shopName, forKey: .shopName)
        try values.encode(total, forKey: .total)
        try values.encode(currency, forKey: .currency)
        try values.encode(status, forKey: .status)
    }
}

struct BudgetReceiptSummaryWire: Codable, Hashable, Sendable, Identifiable {
    var id: String { receiptId }
    var hasUnknownReviewMetadata: Bool {
        status == .unknown || sourceKind == .unknown || documentKind == .unknown || gatewayStatus == .unknown
    }

    enum ReceiptKindPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case purchase, refund, unknown

        var confirmValue: ReceiptConfirmRequestWire.ReceiptKindPayload? {
            switch self {
            case .purchase: .purchase
            case .refund: .refund
            case .unknown: nil
            }
        }
    }
    enum SourceKindPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case liveText = "live_text", localOcr = "local_ocr", cloudAi = "cloud_ai"
        case paste, photo, email, attachment, unknown
    }
    enum StatusPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case draft, confirmed, needsReview = "needs_review", imported, unknown
    }
    enum DocumentKindPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case receipt, invoice, paymentConfirmation = "payment_confirmation", unknown
    }
    enum GatewayStatusPayload: String, Codable, Hashable, Sendable, APIResponseStringEnum {
        case registered, paid, unknown
    }

    var chainKey: String?
    var createdAt: Double
    var currency: String?
    var displayShopName: String?
    var documentKind: DocumentKindPayload?
    var dueDate: String?
    var evidenceForReceiptId: String?
    var feeAmount: String?
    var forwardedManually: Bool
    var forwardedSenderDomain: String?
    var gateway: String?
    var gatewayStatus: GatewayStatusPayload?
    var hasDocument: Bool?
    var imageAvailable: Bool
    var imageExpiresAt: Double?
    var importExpiresAt: Double?
    var invoiceNumber: String?
    var linkGroup: ReceiptDeviceGroupReference?
    var linked: Bool
    var linkedAccountId: String?
    var linkedEntryRef: String?
    var linkedTransaction: Components.Schemas.BudgetReceiptLinkedTransaction?
    var mathDelta: String?
    var payeeHost: String?
    var paymentMethod: String?
    var rawNip: String?
    var rawShopName: String?
    var rawTextExpiresAt: Double?
    var receiptDate: String?
    var receiptId: String
    var receiptKind: ReceiptKindPayload
    var receiptTime: String?
    var shopId: String?
    var sourceKind: SourceKindPayload
    var status: StatusPayload
    var totalAmount: String?
    var updatedAt: Double
    var version: Int

    init(receiptId: String, rawShopName: String? = nil, chainKey: String? = nil, version: Int = 1,
         receiptDate: String? = "2026-11-22", totalAmount: String? = "12.34", currency: String? = "PLN",
         receiptKind: ReceiptKindPayload = .purchase, status: StatusPayload = .imported,
         sourceKind: SourceKindPayload = .email, createdAt: Double = 0, updatedAt: Double = 0,
         rawNip: String? = nil, receiptTime: String? = nil, paymentMethod: String? = "card",
         linked: Bool = false, linkedAccountId: String? = nil, linkedEntryRef: String? = nil,
         imageAvailable: Bool = false, imageExpiresAt: Double? = nil, rawTextExpiresAt: Double? = nil,
         mathDelta: String? = nil, shopId: String? = nil, documentKind: DocumentKindPayload? = nil,
         dueDate: String? = nil, evidenceForReceiptId: String? = nil, feeAmount: String? = nil,
         forwardedManually: Bool = false, forwardedSenderDomain: String? = nil, gateway: String? = nil,
         gatewayStatus: GatewayStatusPayload? = nil, hasDocument: Bool? = nil, importExpiresAt: Double? = nil,
         invoiceNumber: String? = nil, payeeHost: String? = nil,
         linkedTransaction: Components.Schemas.BudgetReceiptLinkedTransaction? = nil, displayShopName: String? = nil,
         linkGroup: ReceiptDeviceGroupReference? = nil) {
        self.chainKey = chainKey
        self.createdAt = createdAt
        self.currency = currency
        self.displayShopName = displayShopName
        self.documentKind = documentKind
        self.dueDate = dueDate
        self.evidenceForReceiptId = evidenceForReceiptId
        self.feeAmount = feeAmount
        self.forwardedManually = forwardedManually
        self.forwardedSenderDomain = forwardedSenderDomain
        self.gateway = gateway
        self.gatewayStatus = gatewayStatus
        self.hasDocument = hasDocument
        self.imageAvailable = imageAvailable
        self.imageExpiresAt = imageExpiresAt
        self.importExpiresAt = importExpiresAt
        self.invoiceNumber = invoiceNumber
        self.linkGroup = linkGroup
        self.linked = linked
        self.linkedAccountId = linkedAccountId
        self.linkedEntryRef = linkedEntryRef
        self.linkedTransaction = linkedTransaction
        self.mathDelta = mathDelta
        self.payeeHost = payeeHost
        self.paymentMethod = paymentMethod
        self.rawNip = rawNip
        self.rawShopName = rawShopName
        self.rawTextExpiresAt = rawTextExpiresAt
        self.receiptDate = receiptDate
        self.receiptId = receiptId
        self.receiptKind = receiptKind
        self.receiptTime = receiptTime
        self.shopId = shopId
        self.sourceKind = sourceKind
        self.status = status
        self.totalAmount = totalAmount
        self.updatedAt = updatedAt
        self.version = version
    }

    private enum CodingKeys: String, CodingKey {
        case chainKey = "chain_key", createdAt = "created_at", currency, displayShopName = "display_shop_name"
        case documentKind = "document_kind"
        case dueDate = "due_date", evidenceForReceiptId = "evidence_for_receipt_id", feeAmount = "fee_amount"
        case forwardedManually = "forwarded_manually", forwardedSenderDomain = "forwarded_sender_domain"
        case gateway, gatewayStatus = "gateway_status", hasDocument = "has_document", imageAvailable = "image_available"
        case imageExpiresAt = "image_expires_at", importExpiresAt = "import_expires_at", invoiceNumber = "invoice_number"
        case linkGroup = "link_group", linked, linkedAccountId = "linked_account_id", linkedEntryRef = "linked_entry_ref"
        case linkedTransaction = "linked_transaction", mathDelta = "math_delta"
        case payeeHost = "payee_host", paymentMethod = "payment_method", rawNip = "raw_nip", rawShopName = "raw_shop_name"
        case rawTextExpiresAt = "raw_text_expires_at", receiptDate = "receipt_date", receiptId = "receipt_id"
        case receiptKind = "receipt_kind", receiptTime = "receipt_time", shopId = "shop_id", sourceKind = "source_kind"
        case status, totalAmount = "total_amount", updatedAt = "updated_at", version
    }

    init(from decoder: any Decoder) throws {
        try self.init(from: decoder, allowsOmittedNullableKeys: false)
    }

    init(from decoder: any Decoder, allowsOmittedNullableKeys: Bool) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func nullable<T: Decodable>(_ type: T.Type, _ key: CodingKeys) throws -> T? {
            if allowsOmittedNullableKeys {
                return try values.decodeIfPresent(type, forKey: key)
            }
            return try values.decode(T?.self, forKey: key)
        }
        chainKey = try nullable(String.self, .chainKey)
        createdAt = try values.decode(Double.self, forKey: .createdAt)
        currency = try nullable(String.self, .currency)
        displayShopName = try values.decodeIfPresent(String.self, forKey: .displayShopName)
        documentKind = try values.decodeIfPresent(DocumentKindPayload.self, forKey: .documentKind)
        dueDate = try values.decodeIfPresent(String.self, forKey: .dueDate)
        evidenceForReceiptId = try values.decodeIfPresent(String.self, forKey: .evidenceForReceiptId)
        feeAmount = try values.decodeIfPresent(String.self, forKey: .feeAmount)
        forwardedManually = try values.decodeIfPresent(Bool.self, forKey: .forwardedManually) ?? false
        forwardedSenderDomain = try values.decodeIfPresent(String.self, forKey: .forwardedSenderDomain)
        gateway = try values.decodeIfPresent(String.self, forKey: .gateway)
        gatewayStatus = try values.decodeIfPresent(GatewayStatusPayload.self, forKey: .gatewayStatus)
        hasDocument = try values.decodeIfPresent(Bool.self, forKey: .hasDocument)
        imageAvailable = try values.decode(Bool.self, forKey: .imageAvailable)
        imageExpiresAt = try nullable(Double.self, .imageExpiresAt)
        importExpiresAt = try values.decodeIfPresent(Double.self, forKey: .importExpiresAt)
        invoiceNumber = try values.decodeIfPresent(String.self, forKey: .invoiceNumber)
        // A missing or malformed optional marker must not break ordinary review.
        linkGroup = try? values.decode(ReceiptDeviceGroupReference.self, forKey: .linkGroup)
        linked = try values.decode(Bool.self, forKey: .linked)
        linkedAccountId = try nullable(String.self, .linkedAccountId)
        linkedEntryRef = try nullable(String.self, .linkedEntryRef)
        linkedTransaction = try values.decodeIfPresent(
            Components.Schemas.BudgetReceiptLinkedTransaction.self, forKey: .linkedTransaction
        )
        mathDelta = try nullable(String.self, .mathDelta)
        payeeHost = try values.decodeIfPresent(String.self, forKey: .payeeHost)
        paymentMethod = try nullable(String.self, .paymentMethod)
        rawNip = try nullable(String.self, .rawNip)
        rawShopName = try nullable(String.self, .rawShopName)
        rawTextExpiresAt = try nullable(Double.self, .rawTextExpiresAt)
        receiptDate = try nullable(String.self, .receiptDate)
        receiptId = try values.decode(String.self, forKey: .receiptId)
        receiptKind = try values.decode(ReceiptKindPayload.self, forKey: .receiptKind)
        receiptTime = try nullable(String.self, .receiptTime)
        shopId = try nullable(String.self, .shopId)
        sourceKind = try values.decode(SourceKindPayload.self, forKey: .sourceKind)
        status = try values.decode(StatusPayload.self, forKey: .status)
        totalAmount = try nullable(String.self, .totalAmount)
        updatedAt = try values.decode(Double.self, forKey: .updatedAt)
        version = try values.decode(Int.self, forKey: .version)
    }
}

struct ReceiptDetailWire: Codable, Hashable, Sendable {
    var summary: BudgetReceiptSummaryWire
    var lines: [Components.Schemas.BudgetReceiptLine]
    var paymentEvidence: [Components.Schemas.BudgetReceiptPaymentEvidence]
    var fxLink: Components.Schemas.BudgetReceiptFx?
    var hasUnknownReviewMetadata: Bool {
        summary.hasUnknownReviewMetadata || paymentEvidence.contains { $0.gatewayStatus == .unknown }
    }

    init(summary: BudgetReceiptSummaryWire, lines: [Components.Schemas.BudgetReceiptLine],
         paymentEvidence: [Components.Schemas.BudgetReceiptPaymentEvidence] = [],
         fxLink: Components.Schemas.BudgetReceiptFx? = nil) {
        self.summary = summary
        self.lines = lines
        self.paymentEvidence = paymentEvidence
        self.fxLink = fxLink
    }

    private enum CodingKeys: String, CodingKey {
        case lines, paymentEvidence = "payment_evidence", fxLink = "fx_link"
    }

    init(from decoder: any Decoder) throws {
        // Older scan/confirm responses may omit nullable fields from the shared summary.
        summary = try BudgetReceiptSummaryWire(from: decoder, allowsOmittedNullableKeys: true)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lines = try values.decode([Components.Schemas.BudgetReceiptLine].self, forKey: .lines)
        paymentEvidence = try values.decodeIfPresent(
            [Components.Schemas.BudgetReceiptPaymentEvidence].self, forKey: .paymentEvidence
        ) ?? []
        fxLink = try values.decodeIfPresent(Components.Schemas.BudgetReceiptFx.self, forKey: .fxLink)
    }

    func encode(to encoder: any Encoder) throws {
        try summary.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(lines, forKey: .lines)
        try values.encode(paymentEvidence, forKey: .paymentEvidence)
        try values.encodeIfPresent(fxLink, forKey: .fxLink)
    }
}

struct ReceiptPaymentEvidenceWire: Codable, Hashable, Sendable {
    typealias GatewayStatusPayload = BudgetReceiptSummaryWire.GatewayStatusPayload

    var feeAmount: String?
    var gateway: String?
    var gatewayStatus: GatewayStatusPayload?
    var receiptDate: String?
    var receiptId: String
    var totalAmount: String?

    private enum CodingKeys: String, CodingKey {
        case feeAmount = "fee_amount", gateway, gatewayStatus = "gateway_status"
        case receiptDate = "receipt_date", receiptId = "receipt_id", totalAmount = "total_amount"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        feeAmount = try values.decode(String?.self, forKey: .feeAmount)
        gateway = try values.decode(String?.self, forKey: .gateway)
        gatewayStatus = try values.decode(GatewayStatusPayload?.self, forKey: .gatewayStatus)
        receiptDate = try values.decode(String?.self, forKey: .receiptDate)
        receiptId = try values.decode(String.self, forKey: .receiptId)
        totalAmount = try values.decode(String?.self, forKey: .totalAmount)
    }
}
