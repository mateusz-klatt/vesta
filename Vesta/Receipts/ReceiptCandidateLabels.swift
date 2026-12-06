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
    struct Row: Hashable, Sendable {
        let candidate: ReceiptCandidate
        let headline: String
    }

    private enum ReviewRowBody: Hashable {
        case plain(String)
        case fx(receiptAmount: String, bookedAmount: String, quotedRateAndDate: String?, conflicting: Bool)
    }

    private struct ReviewRowSignature: Hashable {
        let headline: String
        let body: ReviewRowBody
    }

    private struct ScanRowSignature: Hashable {
        let headline: String
        let isFXConflicting: Bool
    }

    /// Appends each row's account label only where two or more rows share the same visible text,
    /// so a label never changes a row the owner can already tell apart. A row without a label stays as it is.
    static func rowTexts(texts: [String], accountLabels: [String?]) -> [String] {
        precondition(texts.count == accountLabels.count, "Each candidate row needs its own label slot")
        return rowTexts(zip(texts, accountLabels).map { (key: $0, headline: $0, accountLabel: $1) })
    }

    /// Builds receipt-review candidate rows, distinguishing colliding rows by masked account label.
    static func reviewRows(for candidates: [ReceiptCandidate]) -> [Row] {
        let signatures = candidates.map(reviewSignature(for:))
        let headlines = rowTexts(zip(signatures, candidates).map {
            (key: $0, headline: $0.headline, accountLabel: $1.accountLabel)
        })
        return zip(candidates, headlines).map { Row(candidate: $0, headline: $1) }
    }

    /// Builds receipt-scan candidate rows, distinguishing colliding rows by masked account label.
    static func scanRows(for candidates: [ReceiptCandidate]) -> [Row] {
        let signatures = candidates.map(scanSignature(for:))
        let headlines = rowTexts(zip(signatures, candidates).map {
            (key: $0, headline: $0.headline, accountLabel: $1.accountLabel)
        })
        return zip(candidates, headlines).map { Row(candidate: $0, headline: $1) }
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

    private static func reviewSignature(for candidate: ReceiptCandidate) -> ReviewRowSignature {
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
        return ReviewRowSignature(headline: headline, body: body)
    }

    private static func scanSignature(for candidate: ReceiptCandidate) -> ScanRowSignature {
        let display = candidate.scanDisplay
        let merchant = candidate.merchantTokenHit ? " ✓" : ""
        return ScanRowSignature(
            headline: "\(display.date) · \(display.amount)\(merchant)",
            isFXConflicting: candidate.isFXConflicting
        )
    }
}
