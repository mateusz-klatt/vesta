import CoreGraphics
import XCTest
@testable import Vesta

/// Regressions for the crumpled-receipt slope fallback. A wrong price on the
/// wrong item corrupts the budget, so an uncertain fit must keep the raw bands.
final class ReceiptSlopeReviewTests: XCTestCase {
    func testFlatUnevenReceiptDoesNotSplitACalculationOrMoveADiscount() {
        let purchase = ReceiptLineOrdering.lines(from: splitColumn())
        XCTAssertEqual(purchase, [
            "MLEKO 2 × 3,00 6,00 A",
            "SER 12,00 A",
            "CHLEB 18,00 A",
            "SOK 24,00 A",
            "DRS KAUCJA PUSZKA",
            "OPAKOWANIA ZWROTNE SUMA",
        ])
        let discount = ReceiptLineOrdering.lines(from: splitColumn(discount: true))
        XCTAssertEqual(discount, [
            "MLEKO 2 × 3,00 6,00 A",
            "SER 12,00 A",
            "OPUST CHLEB -18,00 A",
            "SOK 24,00 A",
            "DRS KAUCJA PUSZKA",
            "OPAKOWANIA ZWROTNE SUMA",
        ])
    }

    func testCompetingMonotoneAssignmentInsideTheMarginRefusesTheFit() {
        // The accepted seed is not unique: moving the top prices onto the
        // neighbouring names stays inside the acceptance margin, and that
        // assignment is not one of the uniform shifts the seeds generate.
        let ordering = ReceiptLineOrdering.ordering(from: ambiguousColumn())
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO",
            "DODATEK",
            "SER",
            "11,00 A 12,00 A",
            "BUŁKA",
            "CHLEB 13,00 A",
            "14,00 A",
            "SOK",
            "MASŁO",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    @MainActor
    func testSingleRowAlternativeKeepsBandsAndSurfacesAReviewNote() async throws {
        // Moving 11,00 A from SER to CHLEB alone adds 0.000631 to its
        // residual under the accepted fit, inside the 0.00125 margin.
        let fragments = fixedWidthFragments([
            ("MLEKO", 0.9051),
            ("SER", 0.8688),
            ("CHLEB", 0.8636),
            ("BUŁKA", 0.8556),
            ("SOK", 0.8367),
            ("WODA", 0.814),
            ("MASŁO", 0.808),
            ("11,00 A", 0.892),
            ("12,00 A", 0.8755),
            ("13,00 A", 0.8163),
            ("14,00 A", 0.8063),
        ])
        let expected = [
            "MLEKO", "11,00 A", "12,00 A", "SER", "CHLEB",
            "BUŁKA", "SOK", "WODA 13,00 A", "MASŁO 14,00 A",
        ]
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), expected)
        XCTAssertTrue(ordering.needsReview)

        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let photo = try await ReceiptPhotoRecognition.read(
            pageCount: 1, loadPage: { _ in image }, recognizer: SlopeFixtureRecognizer(fragments: fragments)
        )
        XCTAssertEqual(photo.text, expected.joined(separator: "\n"))
        XCTAssertEqual(photo.overlapReview, .unresolvedPrices)
    }

    func testOrphanPriceDoesNotUnpairEligibleRows() {
        let names = ["MLEKO", "SER", "CHLEB", "SOK", "WODA", "MASŁO"]
        let prices = ["11,00 A", "12,00 A", "13,00 A", "14,00 A", "15,00 A", "16,00 A"]
        let centers: [CGFloat] = [0.91, 0.85, 0.755, 0.684, 0.59, 0.525]
        var fragments = columns(
            names: names, nameCenters: centers, prices: prices,
            priceCenters: centers.map { $0 + 0.026 }, height: 0.020
        )
        fragments.append(TextFragment(text: "9,99 A", box: CGRect(x: 0.70, y: 0.05, width: 0.12, height: 0.020)))
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), zip(names, prices).map { "\($0) \($1)" } + ["9,99 A"])
        XCTAssertTrue(ordering.needsReview)
    }

    func testNonFiniteGeometryStaysOutOfTheFitAndRequestsReview() {
        let names = ["MLEKO", "SER", "CHLEB", "SOK", "WODA", "MASŁO"]
        let prices = ["11,00 A", "12,00 A", "13,00 A", "14,00 A", "15,00 A", "16,00 A"]
        let centers: [CGFloat] = [0.91, 0.85, 0.755, 0.684, 0.59, 0.525]
        var fragments = columns(
            names: names, nameCenters: centers, prices: prices,
            priceCenters: centers.map { $0 + 0.026 }, height: 0.020
        )
        fragments.append(TextFragment(
            text: "OBRÓT",
            box: CGRect(x: 0.02, y: 0.02, width: 0.30, height: 0.020),
            rowSlope: .infinity
        ))
        fragments.append(TextFragment(
            text: "SKRĘT",
            box: CGRect(x: CGFloat.nan, y: CGFloat.nan, width: CGFloat.nan, height: CGFloat.nan)
        ))
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(
            ordering.lines.map(\.text),
            zip(names, prices).map { "\($0) \($1)" } + ["OBRÓT", "SKRĘT"]
        )
        XCTAssertTrue(ordering.needsReview)
        XCTAssertTrue(ordering.lines.allSatisfy(\.hasFiniteBox))
    }

    /// Quantity and line total are separate right-column fragments. Raw bands
    /// keep the calculation on MLEKO; the box origins are the reviewer's model.
    private func splitColumn(discount: Bool = false) -> [TextFragment] {
        let rows: [(String, CGFloat, CGFloat, CGFloat)] = [
            ("MLEKO", 0.865, 0.08, 0.26),
            ("2 × 3,00", 0.8638, 0.51, 0.086),
            ("6,00 A", 0.8637, 0.75, 0.07),
            ("SER", 0.8482, 0.08, 0.26),
            ("12,00 A", 0.8514, 0.75, 0.07),
            (discount ? "OPUST CHLEB" : "CHLEB", 0.8309, 0.08, 0.26),
            (discount ? "-18,00 A" : "18,00 A", 0.8297, 0.75, 0.07),
            ("SOK", 0.817, 0.08, 0.26),
            ("24,00 A", 0.8173, 0.75, 0.07),
            ("OPAKOWANIA ZWROTNE SUMA", 0.7732, 0.08, 0.26),
            ("DRS KAUCJA PUSZKA", 0.7851, 0.08, 0.26),
        ]
        return rows.map { text, y, x, width in
            TextFragment(text: text, box: CGRect(x: x, y: y, width: width, height: 0.01))
        }
    }

    /// Moving the first two prices to MLEKO and DODATEK is monotone and has
    /// a mean residual of 0.003288 vs. 0.002586, inside the 0.00125 margin.
    private func ambiguousColumn() -> [TextFragment] {
        fixedWidthFragments([
            ("MLEKO", 0.9),
            ("11,00 A", 0.8681),
            ("DODATEK", 0.8893),
            ("SER", 0.881),
            ("12,00 A", 0.868),
            ("BUŁKA", 0.858),
            ("CHLEB", 0.8406),
            ("13,00 A", 0.8389),
            ("SOK", 0.8165),
            ("14,00 A", 0.828),
            ("MASŁO", 0.7967),
        ])
    }

    private func fixedWidthFragments(_ rows: [(String, CGFloat)]) -> [TextFragment] {
        rows.map { text, y in
            let price = text.contains(",")
            return TextFragment(
                text: text,
                box: CGRect(x: price ? 0.75 : 0.08, y: y, width: price ? 0.07 : 0.26, height: 0.01)
            )
        }
    }

    private func columns(
        names: [String], nameCenters: [CGFloat], prices: [String], priceCenters: [CGFloat], height: CGFloat
    ) -> [TextFragment] {
        let left = zip(names, nameCenters).map { text, y in
            TextFragment(text: text, box: CGRect(x: 0.08, y: y - height / 2, width: 0.30, height: height))
        }
        let right = zip(prices, priceCenters).map { text, y in
            TextFragment(text: text, box: CGRect(x: 0.70, y: y - height / 2, width: 0.12, height: height))
        }
        return Array(right.reversed()) + left
    }
}

private struct SlopeFixtureRecognizer: ReceiptTextRecognizing {
    let fragments: [TextFragment]

    func recognize(_: CGImage) async throws -> [TextFragment] { fragments }
}
