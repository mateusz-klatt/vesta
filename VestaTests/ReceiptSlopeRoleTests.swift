import CoreGraphics
import XCTest
@testable import Vesta

final class ReceiptSlopeRoleTests: XCTestCase {
    func testDetachedBareDepositAndSubtotalStayInDepositSection() {
        var rows = slip
        rows[10].amount = "0,50"
        rows[11].amount = "0,50"
        rows[12].amount = "105,50"
        assertPaired(rows)
    }

    func testNoisyRoleWordsAndUpustKeepTheirAmounts() {
        var rows = slip
        rows[4] = ("0PU5T NAPÓJ", "-1,50 P1N")
        rows[6].label = "UPU5T NAPÓJ"
        rows[7].label = "5UMA 0PU5TÓW"
        rows[8] = ("5UMA P1N", "105,00 P1N")
        rows[10].label = "DR5 KAUCJA PUSZKA"
        rows[11].label = "OPAKOWANIA ZWROTNE 5UMA"
        rows[12] = ("D0 ZAP1ATY", "106,00")
        assertPaired(rows)
    }

    func testSecondDiscountCanFollowTheSamePurchase() {
        var rows = slip
        rows[5] = ("OPUST NAPÓJ", "-1,00 A")
        rows[6] = ("CHLEB", "1szt * 9,00 9,00 A")
        rows[7].amount = "-2,50"
        rows[8].amount = "105,50"
        rows[12].amount = "106,50"
        assertPaired(rows)
    }

    func testDetachedVATLetterMovesWithTheAmount() {
        assertPaired(slip, splitVATAt: 2)
    }

    private typealias Row = (label: String, amount: String?)

    private let slip: [Row] = [
        ("PARAGON FISKALNY", nil),
        ("PALIWO", "10,00L * 6,00 60,00 B"),
        ("PŁYN DO SPRYSKIWACZY", "1szt * 30,00 30,00 A"),
        ("NAPÓJ", "1szt * 9,00 9,00 A"),
        ("OPUST NAPÓJ", "-1,50 A"),
        ("NAPÓJ", "1szt * 9,00 9,00 A"),
        ("RABAT NAPÓJ", "-1,50 A"),
        ("SUMA OPUSTÓW", "-3,00"),
        ("SUMA PLN", "105,00"),
        ("OPAKOWANIA ZWROTNE WYDANIA", nil),
        ("DRS KAUCJA PUSZKA", "2 * 0,50 1,00"),
        ("OPAKOWANIA ZWROTNE SUMA", "1,00"),
        ("DO ZAPŁATY", "106,00"),
    ]

    private func assertPaired(
        _ rows: [Row], splitVATAt: Int? = nil, file: StaticString = #filePath, line: UInt = #line
    ) {
        let rowPitches: [CGFloat] = [0.022, 0.022, 0.022, 0.022, 0.022, 0.022, 0.022, 0.018, 0.017, 0.016, 0.015, 0.014]
        let boxHeight: CGFloat = 0.010
        var y: CGFloat = 0.92
        var fragments: [TextFragment] = []
        for (index, row) in rows.enumerated() {
            let labelBox = CGRect(x: 0.08, y: y, width: 0.014 * CGFloat(row.label.count), height: boxHeight)
            fragments.append(TextFragment(text: row.label, box: labelBox))
            if let amount = row.amount {
                let width = 0.014 * CGFloat(amount.count)
                let priceX = 0.91 - width
                let progress = CGFloat(index) / CGFloat(rows.count - 1)
                let radians = (2 + 2 * progress) * CGFloat.pi / 180
                let rise = tan(radians) * (priceX + width / 2 - labelBox.midX) + 0.0015 * sin(progress * CGFloat.pi)
                let priceBox = CGRect(x: priceX, y: y + rise, width: width, height: boxHeight)
                if index == splitVATAt {
                    let letterBox = CGRect(x: priceBox.maxX - 0.014, y: priceBox.minY, width: 0.014, height: boxHeight)
                    let numericBox = CGRect(x: priceX, y: priceBox.minY, width: width - 0.028, height: boxHeight)
                    fragments.append(TextFragment(text: String(amount.dropLast(2)), box: numericBox))
                    fragments.append(TextFragment(text: String(amount.suffix(1)), box: letterBox))
                } else {
                    fragments.append(TextFragment(text: amount, box: priceBox))
                }
            }
            if index < rowPitches.count { y -= rowPitches[index] }
        }
        let result = ReceiptLineOrdering.ordering(from: Array(fragments.reversed()))
        let expected = rows.map { [$0.label, $0.amount].compactMap { $0 }.joined(separator: " ") }
        XCTAssertEqual(result.lines.map(\.text), expected, file: file, line: line)
        XCTAssertFalse(result.needsReview, file: file, line: line)
    }
}
