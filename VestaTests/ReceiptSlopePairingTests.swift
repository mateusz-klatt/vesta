import CoreGraphics
import Foundation
import XCTest
@testable import Vesta

/// A crumpled fuel slip whose glyph baselines stay level while the price column
/// walks. Vision then reports no usable row slope, and a single tilt cannot
/// pair the columns once the walk exceeds half a line.
final class ReceiptSlopePairingTests: XCTestCase {
    func testProgressiveSlopeKeepsEachPriceWithItsName() {
        assertPaired(tilt: 1)
    }

    func testNegativeProgressiveSlopeKeepsEachPriceWithItsName() {
        assertPaired(tilt: -1)
    }

    func testLevelReceiptKeepsPricesOnTheirPrintedRows() {
        assertPaired(tilt: 0)
    }

    func testShortReceiptFallsBackToRawBands() {
        // Three amounts do not constrain a local slope. Prices stay in the raw
        // y-bands, including a price that has landed on the neighbouring name.
        let lines = ReceiptLineOrdering.lines(from: fragments(rows: Array(slip.prefix(4)), tilt: 1))
        XCTAssertEqual(lines, [
            "PARAGON FISKALNY 10,00L * 6,00 60,00 B",
            "1szt * 30,00 30,00 A",
            "FUEL95 ACT. Pompa # 3 1szt * 9,00 9,00 A",
            "WASHER FLUID 3.5L EKO, szt",
            "DRINK XY 250ml, sz",
        ])
    }

    func testPriceWithNoNameAlongTheSlopeStaysUnpaired() {
        // The extra amount sits in the price column but more than the fit's
        // slope window below every name. It must stay visible on its own line.
        var pieces = fragments(rows: slip, tilt: 1)
        let orphan = TextFragment(text: "8,88 B", box: CGRect(x: 0.826, y: 0.556, width: 0.084, height: 0.010))
        pieces.append(orphan)
        let lines = ReceiptLineOrdering.lines(from: pieces)
        XCTAssertEqual(lines, pairedLines + ["8,88 B"])
        XCTAssertFalse(lines.contains { $0 != "8,88 B" && $0.contains("8,88") })
    }

    private func assertPaired(tilt: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(ReceiptLineOrdering.lines(from: fragments(rows: slip, tilt: tilt)), pairedLines, file: file, line: line)
        let lines = ReceiptLineOrdering.lines(from: fragments(rows: slip, tilt: tilt))
        XCTAssertEqual(lines.filter { $0.hasPrefix("DRINK XY 250ml, sz 1szt") }.count, 2, file: file, line: line)
        XCTAssertEqual(lines.filter { $0.hasPrefix("OPUST DRINK XY") }.count, 2, file: file, line: line)
        XCTAssertTrue(lines.contains("DRS KAUCJA PUSZKA 2 * 0,50 1,00"), file: file, line: line)
        XCTAssertTrue(lines.contains("OPAKOWANIA ZWROTNE SUMA 1,00"), file: file, line: line)
        XCTAssertTrue(lines.contains("SUMA PLN 105,00"), file: file, line: line)
    }

    /// Item block, then a tighter totals block. The pitch stays under the
    /// column drift, so raw y-overlap attaches prices to the wrong name.
    private let pitches: [CGFloat] = [0.022, 0.022, 0.022, 0.022, 0.022, 0.022, 0.022, 0.018, 0.017, 0.016, 0.015, 0.014]

    private let slip: [(name: String, amount: String?)] = [
        ("PARAGON FISKALNY", nil),
        ("FUEL95 ACT. Pompa # 3", "10,00L * 6,00 60,00 B"),
        ("WASHER FLUID 3.5L EKO, szt", "1szt * 30,00 30,00 A"),
        ("DRINK XY 250ml, sz", "1szt * 9,00 9,00 A"),
        ("OPUST DRINK XY 250ml, sz", "-1,50 A"),
        ("DRINK XY 250ml, sz", "1szt * 9,00 9,00 A"),
        ("OPUST DRINK XY 250ml, sz", "-1,50 A"),
        ("Suma Opustów", "-3,00"),
        ("SUMA PLN", "105,00"),
        ("OPAKOWANIA ZWROTNE WYDANIA", nil),
        ("DRS KAUCJA PUSZKA", "2 * 0,50 1,00"),
        ("OPAKOWANIA ZWROTNE SUMA", "1,00"),
        ("DO ZAPŁATY", "106,00"),
    ]

    private var pairedLines: [String] {
        slip.map { [$0.name, $0.amount].compactMap { $0 }.joined(separator: " ") }
    }

    private func fragments(rows: [(name: String, amount: String?)], tilt: CGFloat) -> [TextFragment] {
        let height: CGFloat = 0.010
        var minY: CGFloat = 0.92
        var built: [TextFragment] = []
        for (index, row) in rows.enumerated() {
            let nameWidth = 0.014 * CGFloat(row.name.count)
            let nameBox = CGRect(x: 0.08, y: minY, width: nameWidth, height: height)
            let nameSlope: CGFloat? = nameWidth > 0.10 ? 0 : nil
            let name = TextFragment(text: row.name, box: nameBox, rowSlope: nameSlope)
            if let price = row.amount {
                let progress = rows.count > 1 ? CGFloat(index) / CGFloat(rows.count - 1) : 0
                let radians = (2 + 2 * progress) * CGFloat.pi / 180
                let priceWidth = 0.014 * CGFloat(price.count)
                let priceX = 0.91 - priceWidth
                let run = priceX + priceWidth / 2 - nameBox.midX
                let rise = tilt * (tan(radians) * run + 0.0015 * sin(progress * CGFloat.pi))
                let priceBox = CGRect(x: priceX, y: nameBox.minY + rise, width: priceWidth, height: height)
                let priceSlope: CGFloat? = priceWidth > 0.10 ? 0 : nil
                built.append(TextFragment(text: price, box: priceBox, rowSlope: priceSlope))
            }
            built.append(name)
            if index < pitches.count { minY -= pitches[index] }
        }
        return Array(built.reversed())
    }
}
