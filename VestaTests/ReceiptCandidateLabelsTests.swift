import Foundation
import XCTest
@testable import Vesta

@MainActor
final class ReceiptCandidateLabelsTests: XCTestCase {
    private let receiptID = "00000000-0000-0000-0000-000000000001"
    private let labelA = "•• 1234"
    private let labelB = "•• 5678"
    private let labelC = "•• 9012"

    func testDecoderKeepsValidLabelAndDecodesWithAndWithoutField() throws {
        for label in [labelA, "•• 0000"] {
            let decoded = try decodeCandidate(accountLabel: label)
            XCTAssertEqual(decoded.accountLabel, label)

            let roundTripped = try JSONDecoder().decode(ReceiptCandidate.self, from: JSONEncoder().encode(decoded))
            XCTAssertEqual(roundTripped.accountLabel, label)
        }

        let withoutField = try decodeCandidate(accountLabel: nil)
        XCTAssertNil(withoutField.accountLabel)
        let roundTrippedNil = try JSONDecoder().decode(ReceiptCandidate.self, from: JSONEncoder().encode(withoutField))
        XCTAssertNil(roundTrippedNil.accountLabel)

        XCTAssertEqual(ReceiptCandidate(accountId: "a", entryReference: "e", accountLabel: labelA).accountLabel, labelA)
        XCTAssertNil(ReceiptCandidate(accountId: "a", entryReference: "e", accountLabel: "1234").accountLabel)
    }

    func testDecoderTreatsMalformedAccountLabelAsAbsentWithoutDroppingCandidate() throws {
        let malformed: [Any] = [
            NSNull(),
            "",
            "•• 123",
            "•• 12345",
            "•• 1234" + String(repeating: "9", count: 300),
            " •• 1234",
            "•• 1234 ",
            "1234",
            "** 1234",
            "•• 12a4",
            "•• 12\u{0663}4",
            "••\u{00A0}1234",
            "•• \u{0301}123",
            1234,
            true,
            [labelA],
            ["label": labelA],
        ]
        for value in malformed {
            var object = candidateObject()
            object["account_label"] = value
            let data = try JSONSerialization.data(withJSONObject: [
                "receipt": receiptObject(),
                "candidates": [object],
            ])
            let detail = try JSONDecoder().decode(ReceiptDetailResult.self, from: data)
            let candidate = try XCTUnwrap(detail.candidates?.first, "Candidate must not be dropped for \(value)")
            XCTAssertEqual(detail.candidates?.count, 1)
            XCTAssertNil(candidate.accountLabel, "Malformed label must be treated as absent for \(value)")
        }
    }

    func testRowTextsAppendsLabelOnlyOnCollidingRows() {
        XCTAssertEqual(
            ReceiptCandidateLabels.rowTexts(
                texts: ["d · 1", "d · 1", "e · 1"],
                accountLabels: [labelA, labelB, labelC]
            ),
            ["d · 1 · \(labelA)", "d · 1 · \(labelB)", "e · 1"]
        )
        XCTAssertEqual(
            ReceiptCandidateLabels.rowTexts(texts: ["d · 1", "d · 2"], accountLabels: [labelA, labelB]),
            ["d · 1", "d · 2"]
        )
        XCTAssertEqual(
            ReceiptCandidateLabels.rowTexts(texts: ["d · 1", "d · 1"], accountLabels: [labelA, nil]),
            ["d · 1 · \(labelA)", "d · 1"]
        )
        XCTAssertEqual(ReceiptCandidateLabels.rowTexts(texts: [], accountLabels: []), [])
    }

    func testReviewRowsShowLabelOnlyWhenRowsReadIdentically() throws {
        // Colliding non-FX rows show labels; a distinct date does not.
        let colliding = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelA),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelB),
            ReceiptCandidate(accountId: "a3", entryReference: "e3", amount: "12.34",
                             bookingDate: "2026-11-23", accountLabel: labelC),
        ]
        XCTAssertEqual(
            ReceiptCandidateLabels.reviewRows(for: colliding).map(\.headline),
            ["2026-11-22 · \(labelA)", "2026-11-22 · \(labelB)", "2026-11-23"]
        )

        // Same date but different amounts or currencies already read differently, so no label is shown.
        let differentAmounts = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelA),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "15.00",
                             bookingDate: "2026-11-22", accountLabel: labelB),
            ReceiptCandidate(accountId: "a3", entryReference: "e3", amount: "12.34", currency: "EUR",
                             bookingDate: "2026-11-22", accountLabel: labelC),
        ]
        XCTAssertEqual(
            ReceiptCandidateLabels.reviewRows(for: differentAmounts).map(\.headline),
            ["2026-11-22", "2026-11-22", "2026-11-22"]
        )

        // Fallback dates and .unknown sign stripping that render identically still collide.
        let fallbackAndUnknown = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "-12.34",
                             creditDebitIndicator: .unknown, transactionDate: "2026-11-22",
                             bookingDate: nil, accountLabel: labelA),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: nil),
            ReceiptCandidate(accountId: "a3", entryReference: "e3", amount: "12.34",
                             transactionDate: nil, bookingDate: nil, accountLabel: labelB),
            ReceiptCandidate(accountId: "a4", entryReference: "e4", amount: "12.34",
                             transactionDate: nil, bookingDate: nil, accountLabel: labelC),
        ]
        XCTAssertEqual(
            ReceiptCandidateLabels.reviewRows(for: fallbackAndUnknown).map(\.headline),
            ["2026-11-22 · \(labelA)", "2026-11-22", "— · \(labelB)", "— · \(labelC)"]
        )

        // FX candidates collide only when headline and rendered FX breakdown match.
        let fxSameA = try decodeFX(receiptAmount: "100.00", conflicting: false)
        let fxSameB = try decodeFX(receiptAmount: "100.00", conflicting: false)
        let fxDifferentAmount = try decodeFX(receiptAmount: "101.00", conflicting: false)
        let fxRows = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", bookingDate: "2026-11-22",
                             fx: fxSameA, accountLabel: labelA),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", bookingDate: "2026-11-22",
                             fx: fxSameB, accountLabel: labelB),
            ReceiptCandidate(accountId: "a3", entryReference: "e3", bookingDate: "2026-11-22",
                             fx: fxDifferentAmount, accountLabel: labelC),
        ]
        XCTAssertEqual(
            ReceiptCandidateLabels.reviewRows(for: fxRows).map(\.headline),
            ["2026-11-22 · \(labelA)", "2026-11-22 · \(labelB)", "2026-11-22"]
        )
    }

    func testScanRowsAndStoreAndFlowExposeCollidingLabelsOnly() async throws {
        let sameDateA = ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "4.51",
                                         transactionDate: "2026-12-03", merchantTokenHit: true, accountLabel: labelA)
        let sameDateB = ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "4.51",
                                         transactionDate: "2026-12-03", merchantTokenHit: true, accountLabel: nil)
        let differentMerchant = ReceiptCandidate(accountId: "a3", entryReference: "e3", amount: "4.51",
                                                 transactionDate: "2026-12-03", merchantTokenHit: false, accountLabel: labelC)
        let distinctDate = ReceiptCandidate(accountId: "a4", entryReference: "e4", amount: "4.51",
                                            transactionDate: "2026-12-04", merchantTokenHit: true, accountLabel: labelB)
        XCTAssertEqual(
            ReceiptCandidateLabels.scanRows(for: [sameDateA, sameDateB, differentMerchant, distinctDate]).map(\.headline),
            ["2026-12-03 · 4.51 PLN ✓ · \(labelA)", "2026-12-03 · 4.51 PLN ✓", "2026-12-03 · 4.51 PLN", "2026-12-04 · 4.51 PLN ✓"]
        )

        let summary = ReceiptReviewSummary(receiptId: receiptID, version: 2)
        let detail = ReceiptDetail(summary: summary, lines: [])
        let reviewCandidates = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelA),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelB),
            ReceiptCandidate(accountId: "a3", entryReference: "e3", amount: "12.34",
                             bookingDate: "2026-11-23", accountLabel: labelC),
        ]
        let stub = LabelReviewStub(detail: .init(receipt: detail, candidates: reviewCandidates))
        let store = ReceiptReviewStore(api: stub, scope: .testScope(), allowsEvidence: { true })
        await store.load()
        await store.select(summary)
        XCTAssertEqual(
            store.candidateRows.map(\.headline),
            ["2026-11-22 · \(labelA)", "2026-11-22 · \(labelB)", "2026-11-23"]
        )

        let parsed = ReceiptParseResult(
            candidates: [sameDateA, sameDateB, distinctDate],
            draft: detail,
            receiptId: receiptID,
            version: 2
        )
        let flow = ReceiptFlow(api: MockReceiptsAPI(parseResult: parsed))
        flow.useText("Shop\n4.51 PLN")
        await flow.send()
        XCTAssertEqual(
            flow.candidateRows.map(\.headline),
            ["2026-12-03 · 4.51 PLN ✓ · \(labelA)", "2026-12-03 · 4.51 PLN ✓", "2026-12-04 · 4.51 PLN ✓"]
        )
    }

    func testBankTextsOrderRedactionDeduplicationAndBidiIsolation() throws {
        let both = ReceiptCandidate(
            accountId: "a1", entryReference: "e1",
            counterparty: "  Corner Bakery  ", title: "  Card payment  "
        )
        XCTAssertEqual(ReceiptCandidateLabels.bankTexts(for: both).lines, ["Corner Bakery", "Card payment"])
        XCTAssertFalse(ReceiptCandidateLabels.bankTexts(for: both).isEmpty)

        // Exact server redaction sentinel and blanks are omitted; counterparty remains first when title survives.
        let redactedParty = ReceiptCandidate(
            accountId: "a2", entryReference: "e2",
            counterparty: "[usunięto]", title: "Invoice 42"
        )
        XCTAssertEqual(ReceiptCandidateLabels.bankTexts(for: redactedParty).lines, ["Invoice 42"])
        let paddedRedacted = ReceiptCandidate(
            accountId: "a3", entryReference: "e3",
            counterparty: "  [usunięto]  ", title: "   "
        )
        XCTAssertTrue(ReceiptCandidateLabels.bankTexts(for: paddedRedacted).isEmpty)

        // Matching counterparty and title collapse to one line, matching web candidateBankText.
        let duplicate = ReceiptCandidate(
            accountId: "a4", entryReference: "e4",
            counterparty: "Coffee Shop", title: "Coffee Shop"
        )
        XCTAssertEqual(ReceiptCandidateLabels.bankTexts(for: duplicate).lines, ["Coffee Shop"])

        // Bidi helper isolates untrusted text with Unicode FSI/PDI (equivalent to <bdi>).
        let rtl = "مخبز"
        XCTAssertEqual(ReceiptCandidateLabels.bidiIsolated(rtl), "\u{2068}\(rtl)\u{2069}")

        // Distinct bank texts avoid unnecessary account labels; identical bank texts still disambiguate.
        let distinctTextRows = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelA, counterparty: "Bakery"),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelB, counterparty: "Cafe"),
        ]
        XCTAssertEqual(
            ReceiptCandidateLabels.reviewRows(for: distinctTextRows).map(\.headline),
            ["2026-11-22", "2026-11-22"]
        )
        XCTAssertEqual(
            ReceiptCandidateLabels.scanRows(for: distinctTextRows).map(\.headline),
            ["2026-11-22 · 12.34 PLN ✓", "2026-11-22 · 12.34 PLN ✓"]
        )

        let sameTextRows = [
            ReceiptCandidate(accountId: "a1", entryReference: "e1", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelA, counterparty: "Bakery", title: "Coffee"),
            ReceiptCandidate(accountId: "a2", entryReference: "e2", amount: "12.34",
                             bookingDate: "2026-11-22", accountLabel: labelB, counterparty: "Bakery", title: "Coffee"),
        ]
        XCTAssertEqual(
            ReceiptCandidateLabels.reviewRows(for: sameTextRows).map(\.headline),
            ["2026-11-22 · \(labelA)", "2026-11-22 · \(labelB)"]
        )

        // Malformed non-string bank text fields are treated as absent without dropping the candidate.
        var malformed = candidateObject()
        malformed["counterparty"] = 1234
        malformed["title"] = ["not-a-string"]
        let data = try JSONSerialization.data(withJSONObject: ["receipt": receiptObject(), "candidates": [malformed]])
        let detail = try JSONDecoder().decode(ReceiptDetailResult.self, from: data)
        let candidate = try XCTUnwrap(detail.candidates?.first)
        XCTAssertNil(candidate.counterparty)
        XCTAssertNil(candidate.title)
    }

    private func decodeCandidate(accountLabel: String?) throws -> ReceiptCandidate {
        var object = candidateObject()
        if let accountLabel { object["account_label"] = accountLabel }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(ReceiptCandidate.self, from: data)
    }

    private func decodeFX(receiptAmount: String, conflicting: Bool) throws -> ReceiptFXWire {
        let json = """
        {
            "source": "nbp",
            "receipt_amount": "\(receiptAmount)",
            "receipt_currency": "EUR",
            "booked_amount": "425.00",
            "booked_currency": "PLN",
            "implied_rate": "4.25",
            "quote": null,
            "stated_rate": null,
            "explicit_fee": null,
            "conflicting": \(conflicting)
        }
        """
        return try JSONDecoder().decode(ReceiptFXWire.self, from: Data(json.utf8))
    }

    private func candidateObject() -> [String: Any] {
        [
            "account_id": "test-account",
            "entry_reference": String(repeating: "a", count: 64),
            "amount": "12.34",
            "currency": "PLN",
            "credit_debit_indicator": "DBIT",
            "transaction_date": NSNull(),
            "booking_date": "2026-11-22",
            "value_date": NSNull(),
            "merchant_token_hit": true,
            "match_strength": "id",
            "date_distance": 0,
            "candidate_token": "test-token",
        ]
    }

    private func receiptObject() -> [String: Any] {
        [
            "receipt_id": receiptID,
            "shop_id": NSNull(),
            "chain_key": NSNull(),
            "raw_shop_name": "Fixture shop",
            "raw_nip": NSNull(),
            "receipt_kind": "purchase",
            "receipt_date": "2026-11-22",
            "receipt_time": NSNull(),
            "total_amount": "12.34",
            "currency": "PLN",
            "payment_method": "card",
            "status": "imported",
            "source_kind": "email",
            "linked": false,
            "linked_account_id": NSNull(),
            "linked_entry_ref": NSNull(),
            "version": 2,
            "created_at": 0,
            "updated_at": 0,
            "image_available": false,
            "image_expires_at": NSNull(),
            "raw_text_expires_at": NSNull(),
            "math_delta": NSNull(),
            "lines": [],
        ]
    }
}

private actor LabelReviewStub: ReceiptReviewAPI {
    private let detail: ReceiptDetailResult

    init(detail: ReceiptDetailResult) {
        self.detail = detail
    }

    func listReviewReceipts(
        cursor: ReceiptReviewCursor?, firstPageFilter: ReceiptReviewListFilter, scope: ReceiptSessionScope
    ) async throws -> ReceiptReviewPage {
        .init(receipts: [detail.receipt.summary])
    }

    func receiptDetail(
        id: String, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetailResult {
        detail
    }

    func receiptDetailForEvidence(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDetailResult {
        detail
    }

    func confirmImportedReceipt(
        _ request: ReceiptConfirmRequest, scope: ReceiptSessionScope, contract: ReceiptReviewContract
    ) async throws -> ReceiptDetail {
        detail.receipt
    }
}
