import XCTest
@testable import Vesta

final class ReceiptConfirmLinesTests: XCTestCase {
    private func line(_ net: String = "10", kind: ReceiptLine.LineKindPayload = .item,
                      gross: String? = nil, discount: String = "0", name: String = "Item",
                      unit: String? = nil) -> ReceiptLine {
        .init(discountAmount: discount, grossLineTotal: gross ?? net, lineKind: kind,
              netLineTotal: net, quantity: "1", rawName: name, rawUnit: unit)
    }

    private func plan(_ original: [ReceiptLine], draft: [ReceiptLine]? = nil,
                      total: String = "10", kind: BudgetReceiptSummaryWire.DocumentKindPayload = .receipt) throws -> ReceiptConfirmLinePlan {
        try ReceiptConfirmLines.planConfirmLines(documentKind: kind, originalLines: original,
                                                draftLines: draft ?? original, total: total)
    }

    func testExactSumAndEquivalentEditsKeepStoredLines() throws {
        let original = [line("3", unit: " "), line("7")]
        var draft = original
        draft[0].rawName = " Item\t"
        draft[0].rawUnit = nil
        draft[0].quantity = "01,000"
        draft[0].grossLineTotal = "3.0"
        draft[0].netLineTotal = "03.00"
        XCTAssertFalse(ReceiptConfirmLines.haveConfirmLinesChanged(original, draft))
        let result = try plan(original, draft: draft)
        XCTAssertNil(result.lines)
        XCTAssertNil(result.adjustment)
    }

    func testExactSumWithEditsSendsCleanLines() throws {
        let result = try plan([line()], draft: [line("010,000", name: " Z\u{0307}ółty\t\n ser ", unit: " szt. ")])
        let sent = try XCTUnwrap(result.lines?.first)
        XCTAssertEqual(sent.rawName, "Żółty ser")
        XCTAssertEqual(sent.rawName.unicodeScalars.first?.value, 0x017B)
        XCTAssertEqual(sent.rawUnit, "szt.")
        XCTAssertEqual(sent.netLineTotal, "10")
        XCTAssertNil(result.adjustment)
    }

    func testRemainderBalancesExactly() throws {
        let result = try plan([line("6.0101"), line("3.9898")])
        XCTAssertEqual(result.adjustment, .remainder(amount: "0.0001"))
        XCTAssertEqual(result.lines?.map(\.netLineTotal), ["6.0101", "3.9898", "0.0001"])
        let remainder = try XCTUnwrap(result.lines?.last)
        XCTAssertEqual(remainder.rawName, "Pozostałe / nierozpoznane pozycje")
        XCTAssertEqual(remainder.lineKind, .item)
        XCTAssertEqual(remainder.quantity, "1")
        XCTAssertEqual(remainder.grossLineTotal, "0.0001")
        XCTAssertEqual(remainder.discountAmount, "0")
        XCTAssertNil(remainder.unitPriceRaw)
        XCTAssertEqual(ReceiptConfirmLines.computeLinesDelta(result.lines?.map(\.netLineTotal) ?? [], total: "10"), 0)
    }

    func testNonPESELElevenDigitRemainderIsAppended() throws {
        let result = try plan([line("0.01")], total: "123456789.05")
        XCTAssertEqual(result.adjustment, .remainder(amount: "123456789.04"))
        XCTAssertEqual(result.lines?.map(\.netLineTotal), ["0.01", "123456789.04"])
        XCTAssertEqual(result.lines?.last?.lineKind, .item)
        XCTAssertEqual(result.lines?.last?.grossLineTotal, "123456789.04")
    }

    func testExcessAndInvalidLinesAreReplacedBySummary() throws {
        for original in [[line("11")], [line("8", gross: "7")], [line("7", name: "\u{200D}Item")]] {
            let result = try plan(original)
            XCTAssertEqual(result.adjustment, .summary(amount: "10"))
            XCTAssertEqual(result.lines?.count, 1)
            let summary = try XCTUnwrap(result.lines?.first)
            XCTAssertEqual(summary.rawName, "Tylko suma")
            XCTAssertEqual(summary.lineKind, .other)
            XCTAssertEqual(summary.quantity, "1")
            XCTAssertEqual(summary.netLineTotal, "10")
            XCTAssertEqual(summary.grossLineTotal, "10")
            XCTAssertEqual(summary.discountAmount, "0")
        }
    }

    func testUnknownLineKindOrTaxCodeUsesTotalWithoutEchoingLines() throws {
        var unknownTax = line(name: "Original item")
        unknownTax.ptuCode = .unknown
        for original in [line(kind: .unknown, name: "Original item"), unknownTax] {
            XCTAssertThrowsError(try ReceiptConfirmLines.cleanConfirmLine(original)) {
                XCTAssertEqual($0 as? ReceiptConfirmLineError, .invalidForm)
            }

            let result = try plan([original])
            XCTAssertEqual(result.adjustment, .summary(amount: "10"))
            XCTAssertEqual(result.lines?.count, 1)
            let summary = try XCTUnwrap(result.lines?.first)
            XCTAssertEqual(summary.rawName, "Tylko suma")
            XCTAssertEqual(summary.lineKind, .other)
            XCTAssertEqual(summary.netLineTotal, "10")
            XCTAssertNil(summary.ptuCode)
        }
    }

    func testLineLimitIncludesRemainder() throws {
        let zero = line("0")
        let atLimit = Array(repeating: zero, count: 300)
        XCTAssertEqual(try plan(atLimit).adjustment, .summary(amount: "10"))
        XCTAssertEqual(try plan(atLimit + [line()]).adjustment, .summary(amount: "10"))
        XCTAssertEqual(try plan(Array(atLimit.dropLast())).lines?.count, 300)
        XCTAssertNil(try plan(Array(atLimit.dropLast()) + [line()]).lines)
    }

    func testRedactedLinesAreNeverEchoed() throws {
        let variants = [line("7", name: " [usunięto] "), line("7", unit: "[usunie\u{0328}to]"),
                        line("7", name: PANRedactor.placeholder)]
        for redacted in variants {
            let result = try plan([redacted])
            XCTAssertEqual(result.adjustment, .summary(amount: "10"))
            XCTAssertEqual(result.lines?.map(\.rawName), ["Tylko suma"])
            let exact = try plan([redacted], total: "7")
            XCTAssertNil(exact.adjustment)
            XCTAssertNil(exact.lines)
        }
    }

    func testEditingRedactedLinesIsBlocked() {
        let redacted = line(name: "[usunięto]")
        for (original, draft) in [([redacted], [line()]), ([line()], [redacted]), ([redacted], [])] {
            XCTAssertThrowsError(try plan(original, draft: draft)) {
                XCTAssertEqual($0 as? ReceiptConfirmLineError, .redactedLinesEditBlocked)
            }
        }
    }

    func testPaymentConfirmationRequiresExactLines() throws {
        XCTAssertNil(try plan([line()], kind: .paymentConfirmation).lines)
        for original in [[line("9")], [line("11")], [line("10", gross: "9")], []] {
            XCTAssertThrowsError(try plan(original, kind: .paymentConfirmation)) {
                XCTAssertEqual($0 as? ReceiptConfirmLineError, .totalMismatch)
            }
        }
        XCTAssertThrowsError(try plan([line(name: "")], kind: .paymentConfirmation)) {
            XCTAssertEqual($0 as? ReceiptConfirmLineError, .invalidForm)
        }
    }

    func testMoneyRejectsIdentifiersAfterNormalization() throws {
        XCTAssertNil(ReceiptConfirmLines.normalizeConfirmMoney("0123456789,0300")) // checksum-valid 11 digits
        XCTAssertNil(ReceiptConfirmLines.normalizeConfirmMoney("-123456789.03"))
        XCTAssertNil(ReceiptConfirmLines.normalizeConfirmMoney("123456789.123"))   // 12 digits
        XCTAssertEqual(ReceiptConfirmLines.normalizeConfirmMoney("123456789.04"), "123456789.04")
        XCTAssertEqual(ReceiptConfirmLines.normalizeConfirmMoney("\n01,2000\t"), "1.2")
        XCTAssertNil(ReceiptConfirmLines.normalizeConfirmMoney("01,20000"))
        XCTAssertNil(ReceiptConfirmLines.normalizeConfirmMoney(String(repeating: "0", count: 80) + "1"))

        var badMoney = line()
        badMoney.unitPriceRaw = "123456789.03"
        XCTAssertEqual(try plan([badMoney]).adjustment, .summary(amount: "10"))
        XCTAssertEqual(try plan([line("0.02")], total: "123456789.05").adjustment, .summary(amount: "123456789.05"))
    }

    func testLineTextChecksLengthControlsAndSplitIdentifiers() throws {
        let longName = String(repeating: "🧾", count: 128)
        let longUnit = String(repeating: "j", count: 16)
        XCTAssertNoThrow(try ReceiptConfirmLines.cleanConfirmLine(line(name: longName, unit: longUnit)))
        for invalid in [line(name: "\u{0301}"), line(name: longName + "x"), line(unit: longUnit + "x"),
                        line(name: String(repeating: "ß", count: 65)),
                        line(name: "Item\u{007F}"), line(unit: "\u{000B}"),
                        line(name: "Item １２３４５６", unit: "١٢٣٤٥٦")] {
            XCTAssertThrowsError(try ReceiptConfirmLines.cleanConfirmLine(invalid)) {
                XCTAssertEqual($0 as? ReceiptConfirmLineError, .invalidForm)
            }
        }
        // Match hestia's NFC confirm validation: "№" and "™" stay 1 scalar in confirm, while "ß" folds to "ss".
        XCTAssertNoThrow(try ReceiptConfirmLines.cleanConfirmLine(line(name: String(repeating: "a", count: 127) + "№")))
        XCTAssertNoThrow(try ReceiptConfirmLines.cleanConfirmLine(line(name: String(repeating: "a", count: 127) + "™")))
        XCTAssertNoThrow(try ReceiptConfirmLines.cleanConfirmLine(line(name: String(repeating: "ß", count: 64))))
    }

    func testMathAndLineKindSigns() throws {
        let accepted = [line("6", gross: "10", discount: "4"), line("0"),
                        line("2", kind: .deposit), line("-2", kind: .deposit),
                        line("-2", kind: .basketDiscount), line("-2", kind: .other),
                        line("0", kind: .other)]
        for allowed in accepted {
            XCTAssertNoThrow(try ReceiptConfirmLines.cleanConfirmLine(allowed))
        }

        let rejected = [line("-2"), line("2", gross: "1", discount: "-1"), line("-1", gross: "1", discount: "2"),
                        line("0", kind: .deposit), line("1", kind: .deposit, gross: "2", discount: "1"),
                        line("0", kind: .basketDiscount), line("2", kind: .basketDiscount),
                        line("-2", kind: .basketDiscount, gross: "-1", discount: "1"),
                        line("2", kind: .other, gross: "3", discount: "1"), line("2", gross: "3")]
        for invalid in rejected {
            XCTAssertThrowsError(try ReceiptConfirmLines.cleanConfirmLine(invalid)) {
                XCTAssertEqual($0 as? ReceiptConfirmLineError, .totalMismatch)
            }
        }
    }

    func testEmptyInvoiceSynthesizesOneLineAndHidesAdjustment() throws {
        let result = try plan([], kind: .invoice)
        let lines = try XCTUnwrap(ReceiptConfirmLines.linesForRequest(
            result, documentKind: .invoice, originalLines: [], draftLines: [], invoiceNumber: nil,
            draftShopName: "", storedShopName: nil, total: "10"
        ))
        XCTAssertEqual(lines.count, 1)
        let summary = try XCTUnwrap(lines.first)
        XCTAssertEqual(summary.rawName, "Document")
        XCTAssertEqual(summary.lineKind, .other)
        XCTAssertEqual(summary.grossLineTotal, "10")
        XCTAssertEqual(summary.netLineTotal, "10")
        XCTAssertEqual(summary.quantity, "1")
        XCTAssertEqual(summary.discountAmount, "0")
        XCTAssertNil(result.adjustment)
        XCTAssertEqual(try plan([]).adjustment, .remainder(amount: "10"))
    }

    func testInvoiceSummaryNameUsesInvoiceNumberThenDraftShopThenStoredShop() {
        let cases: [(number: String?, draft: String, stored: String?, expected: String)] = [
            (" INV-SAMPLE-1\n", "Draft shop", "Stored shop", "INV-SAMPLE-1"),
            ("  ", " Draft  shop ", "Stored shop", "Draft shop"),
            (nil, " \t", " Stored\tshop ", "Stored shop"),
        ]
        for (number, draft, stored, expected) in cases {
            let line = ReceiptConfirmLines.synthesizeInvoiceSummaryLine(
                invoiceNumber: number, draftShopName: draft, storedShopName: stored, normalizedTotal: "10"
            )
            XCTAssertEqual(line.rawName, expected)
        }
    }

    func testInvoiceSummaryNameSkipsRedactedValuesAndDefaultsToDocument() {
        let cases: [(number: String?, draft: String, stored: String?, expected: String)] = [
            ("[usunięto]", "Draft shop", "Stored shop", "Draft shop"),
            ("[usunięto]", " [usunięto] ", "Stored shop", "Stored shop"),
            ("[usunięto]", PANRedactor.placeholder, "[usunięto]", "Document"),
        ]
        for (number, draft, stored, expected) in cases {
            let line = ReceiptConfirmLines.synthesizeInvoiceSummaryLine(
                invoiceNumber: number, draftShopName: draft, storedShopName: stored, normalizedTotal: "10"
            )
            XCTAssertEqual(line.rawName, expected)
        }
    }

    func testTheNoteNamesTheAddedAmount() {
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(ReceiptTotalAdjustment.money("4.5", "USD", us), "$4.50")
        XCTAssertEqual(ReceiptTotalAdjustment.money("0.0125", "USD", us), "$0.0125", "Not rounded")
        XCTAssertEqual(ReceiptTotalAdjustment.money("1234", "JPY", us), "¥1,234")
        XCTAssertTrue(ReceiptTotalAdjustment.money("4.5", "BHD", us).contains("4.500"), "3-decimal currency")
        let pl = ReceiptTotalAdjustment.money("4.5", "PLN", Locale(identifier: "pl_PL"))
        XCTAssertTrue(pl.contains("4,50") && pl.contains("zł"), "Polish locale formatting: \(pl)")
        XCTAssertEqual(ReceiptTotalAdjustment.money("4.5", nil, us), "4.5")
        XCTAssertEqual(ReceiptTotalAdjustment.money("4.5", "", us), "4.5", "Empty currency adds no trailing space")
        XCTAssertEqual(ReceiptTotalAdjustment.money("4.5", "  ", us), "4.5", "Blank currency adds no trailing space")
        XCTAssertEqual(ReceiptTotalAdjustment.money("4.5", "us", us), "4.5 us", "While the currency is being typed")

        func text(_ adjustment: ReceiptTotalAdjustment) -> String {
            var message = adjustment.message(currency: "USD", locale: us)
            message.locale = us
            return String(localized: message)
        }
        XCTAssertEqual(text(.remainder(amount: "4.5")),
                       "The items don’t add up to the total. A line with the difference is added: $4.50")
        XCTAssertEqual(text(.summary(amount: "12.34")),
                       "The items can’t be used. One line with the total replaces them: $12.34")
    }

    func testAdjustmentOnlyShownForSuccessfulFallback() {
        func adjustment(_ lines: [ReceiptLine], total: String = "10",
                        kind: BudgetReceiptSummaryWire.DocumentKindPayload? = nil) -> ReceiptTotalAdjustment? {
            ReceiptConfirmLines.receiptTotalAdjustment(documentKind: kind, originalLines: lines,
                                                       draftLines: lines, total: total)
        }
        XCTAssertEqual(adjustment([line("9")]), .remainder(amount: "1"))
        XCTAssertEqual(adjustment([line("11")]), .summary(amount: "10"))
        XCTAssertNil(adjustment([line()]))
        XCTAssertNil(adjustment([line()], total: "invalid"))
        XCTAssertNil(adjustment([line("9")], kind: .paymentConfirmation))
        XCTAssertNil(adjustment([], kind: .invoice))
    }
}
