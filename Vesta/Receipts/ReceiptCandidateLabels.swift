import Foundation

extension ReceiptFXWire {
    var receiptAmountDisplay: String { "\(receiptAmount) \(receiptCurrency)" }
    var bookedAmountDisplay: String { "\(bookedAmount) \(bookedCurrency)" }
    var quotedRateAndDateDisplay: String? {
        quote.map { "\($0.rate) PLN / \($0.unitCurrency) · \($0.publicationDate)" }
    }
}

/// Distinguishes bank-transaction candidate rows by masked account label only when rows would otherwise read identically.
enum ReceiptCandidateLabels {
    static let redactedSentinel = "[usunięto]"

    /// Masked bank texts for a suggested transaction, counterparty first.
    /// Blank values, server-redacted sentinels, and titles identical to the counterparty are omitted.
    struct BankTexts: Hashable, Sendable {
        let counterparty: String?
        let title: String?

        var isEmpty: Bool { counterparty == nil && title == nil }
        var lines: [String] { [counterparty, title].compactMap { $0 } }
    }

    struct Row: Hashable, Sendable, Identifiable {
        let candidate: ReceiptCandidate
        let headline: String
        let bankTexts: BankTexts

        var id: String { "\(candidate.accountId):\(candidate.entryReference)" }

        init(candidate: ReceiptCandidate, headline: String, bankTexts: BankTexts? = nil) {
            self.candidate = candidate
            self.headline = headline
            self.bankTexts = bankTexts ?? ReceiptCandidateLabels.bankTexts(for: candidate)
        }
    }

    private enum ReviewRowBody: Hashable {
        case plain(String)
        case fx(receiptAmount: String, bookedAmount: String, quotedRateAndDate: String?, conflicting: Bool)
    }

    private struct ReviewRowSignature: Hashable {
        let headline: String
        let body: ReviewRowBody
        let bankTexts: BankTexts
    }

    private struct ScanRowSignature: Hashable {
        let headline: String
        let isFXConflicting: Bool
        let bankTexts: BankTexts
    }

    /// Extracts displayable `counterparty` and `title`, matching the web panel's `[usunięto]` and duplicate rules.
    static func bankTexts(for candidate: ReceiptCandidate) -> BankTexts {
        let counterparty = cleanBankText(candidate.counterparty)
        let rawTitle = cleanBankText(candidate.title)
        let title = rawTitle == counterparty ? nil : rawTitle
        return BankTexts(counterparty: counterparty, title: title)
    }

    /// Wraps untrusted bank text in Unicode First-Strong Isolate (`FSI` … `PDI`), matching HTML `<bdi>`.
    static func bidiIsolated(_ text: String) -> String {
        "\u{2068}\(text)\u{2069}"
    }

    /// Appends each row's account label only where two or more rows share the same visible text,
    /// so a label never changes a row the owner can already tell apart. A row without a label stays as it is.
    static func rowTexts(texts: [String], accountLabels: [String?]) -> [String] {
        precondition(texts.count == accountLabels.count, "Each candidate row needs its own label slot")
        return rowTexts(zip(texts, accountLabels).map { (key: $0, headline: $0, accountLabel: $1) })
    }

    /// Builds receipt-review candidate rows, distinguishing colliding rows by masked account label.
    static func reviewRows(for candidates: [ReceiptCandidate]) -> [Row] {
        let texts = candidates.map(bankTexts(for:))
        let signatures = zip(candidates, texts).map(reviewSignature(for:bankTexts:))
        let headlines = rowTexts(zip(signatures, candidates).map {
            (key: $0, headline: $0.headline, accountLabel: $1.accountLabel)
        })
        return zip(zip(candidates, headlines), texts).map { Row(candidate: $0.0, headline: $0.1, bankTexts: $1) }
    }

    /// Builds receipt-scan candidate rows, distinguishing colliding rows by masked account label.
    static func scanRows(for candidates: [ReceiptCandidate]) -> [Row] {
        let texts = candidates.map(bankTexts(for:))
        let signatures = zip(candidates, texts).map(scanSignature(for:bankTexts:))
        let headlines = rowTexts(zip(signatures, candidates).map {
            (key: $0, headline: $0.headline, accountLabel: $1.accountLabel)
        })
        return zip(zip(candidates, headlines), texts).map { Row(candidate: $0.0, headline: $0.1, bankTexts: $1) }
    }

    private static func cleanBankText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != redactedSentinel else { return nil }
        return trimmed
    }

    private static func rowTexts<Key: Hashable>(
        _ entries: [(key: Key, headline: String, accountLabel: String?)]
    ) -> [String] {
        var counts: [Key: Int] = [:]
        for entry in entries {
            counts[entry.key, default: 0] += 1
        }
        return entries.map { entry in
            guard let label = entry.accountLabel, counts[entry.key, default: 0] > 1 else { return entry.headline }
            return "\(entry.headline) · \(label)"
        }
    }

    private static func reviewSignature(for candidate: ReceiptCandidate, bankTexts: BankTexts) -> ReviewRowSignature {
        let headline = candidate.bookingDate ?? candidate.transactionDate ?? "—"
        let body: ReviewRowBody = if let fx = candidate.fx {
            .fx(
                receiptAmount: fx.receiptAmountDisplay,
                bookedAmount: fx.bookedAmountDisplay,
                quotedRateAndDate: fx.quotedRateAndDateDisplay,
                conflicting: fx.conflicting
            )
        } else {
            .plain("\(candidate.displayAmount) \(candidate.currency)")
        }
        return ReviewRowSignature(headline: headline, body: body, bankTexts: bankTexts)
    }

    private static func scanSignature(for candidate: ReceiptCandidate, bankTexts: BankTexts) -> ScanRowSignature {
        let display = candidate.scanDisplay
        let merchant = candidate.merchantTokenHit ? " ✓" : ""
        return ScanRowSignature(
            headline: "\(display.date) · \(display.amount)\(merchant)",
            isFXConflicting: candidate.isFXConflicting,
            bankTexts: bankTexts
        )
    }
}
