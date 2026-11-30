import Foundation
import XCTest
@testable import Vesta

@MainActor
final class ReceiptFXDisplayTests: XCTestCase {
    func testShowsBothAmountsAndThePublishedNBPRate() throws {
        let quote = """
            {
                "rate": "4.23761", "unit_currency": "EUR", "publication_date": "2026-11-20",
                "table_number": "225/A/NBP/2026", "estimated_amount": "423.76", "difference": "1.24"
            }
            """
        let breakdown = try makeBreakdown(source: "nbp", receiptCurrency: "EUR", quote: quote)

        XCTAssertEqual(breakdown.receiptAmount, "100.00 EUR")
        XCTAssertEqual(breakdown.bookedAmount, "425.00 PLN")
        XCTAssertEqual(breakdown.quotedRateAndDate, "4.23761 PLN / EUR · 2026-11-20")
    }

    func testBankOriginalShowsBothAmountsWithoutAnNBPRate() throws {
        let breakdown = try makeBreakdown(source: "bank_original", receiptCurrency: "USD", quote: "null")

        XCTAssertEqual(breakdown.receiptAmount, "100.00 USD")
        XCTAssertEqual(breakdown.bookedAmount, "425.00 PLN")
        XCTAssertNil(breakdown.quotedRateAndDate)
    }

    private func makeBreakdown(source: String, receiptCurrency: String, quote: String) throws -> ReceiptFXBreakdown {
        let json = """
            {
                "source": "\(source)", "receipt_amount": "100.00", "receipt_currency": "\(receiptCurrency)",
                "booked_amount": "425.00", "booked_currency": "PLN", "implied_rate": "4.25",
                "quote": \(quote), "stated_rate": null, "explicit_fee": null, "conflicting": false
            }
            """
        return ReceiptFXBreakdown(fx: try JSONDecoder().decode(ReceiptFXWire.self, from: Data(json.utf8)))
    }
}
