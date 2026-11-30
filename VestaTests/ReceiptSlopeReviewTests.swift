import CoreGraphics
import XCTest
@testable import Vesta

/// Regressions for the crumpled-receipt slope fallback. A wrong price on the
/// wrong item corrupts the budget, so an uncertain fit must keep the raw bands.
final class ReceiptSlopeReviewTests: XCTestCase {
    func testFlatUnevenReceiptDoesNotSplitACalculationOrMoveADiscount() {
        let purchase = ReceiptLineOrdering.ordering(from: splitColumn())
        XCTAssertEqual(purchase.lines.map(\.text), [
            "MLEKO 2 × 3,00 6,00 A",
            "SER 12,00 A",
            "CHLEB 18,00 A",
            "SOK 24,00 A",
            "DRS KAUCJA PUSZKA",
            "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertFalse(purchase.needsReview)
        let discount = ReceiptLineOrdering.ordering(from: splitColumn(discount: true))
        XCTAssertEqual(discount.lines.map(\.text), [
            "MLEKO 2 × 3,00 6,00 A",
            "SER 12,00 A",
            "OPUST CHLEB -18,00 A",
            "SOK 24,00 A",
            "DRS KAUCJA PUSZKA",
            "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertFalse(discount.needsReview)
    }

    func testSplitCalculationIgnoresRecognizedFooterBesideTheLastPrice() {
        let footer = TextFragment(text: "DZIĘKUJEMY ZA ZAKUPY",
                                  box: CGRect(x: 0.08, y: 0.801, width: 0.26, height: 0.01))
        let afterFooter = TextFragment(text: "KAWA", box: CGRect(x: 0.08, y: 0.793, width: 0.26, height: 0.01))
        let purchase = ReceiptLineOrdering.ordering(from: splitColumn() + [footer, afterFooter])
        XCTAssertEqual(purchase.lines.map(\.text), [
            "MLEKO 2 × 3,00 6,00 A", "SER 12,00 A", "CHLEB 18,00 A", "SOK 24,00 A",
            "DZIĘKUJEMY ZA ZAKUPY", "KAWA", "DRS KAUCJA PUSZKA", "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertFalse(purchase.needsReview)
    }

    func testSteadyTiltKeepsSignedSubtotalOffTheDepositLabel() {
        let fragments = steadyTiltFragments(
            names: [
                ("MLEKO", 0.945), ("SER", 0.870), ("CHLEB", 0.788),
                ("SUMA OPUSTÓW", 0.700), ("DRS KAUCJA", 0.684),
                ("OPAKOWANIA ZWROTNE SUMA", 0.627), ("DO ZAPŁATY", 0.547),
            ],
            prices: [
                ("11,00 A", 0.963), ("12,00 A", 0.888), ("18,00 A", 0.806),
                ("-3,00", 0.696), ("1,00", 0.645), ("39,00", 0.565),
            ]
        )
        // The signed amount is in the discount subtotal's raw band. It is
        // closer to the deposit label after projection along the steady tilt.
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "11,00 A", "MLEKO", "12,00 A", "SER", "18,00 A", "CHLEB",
            "SUMA OPUSTÓW -3,00", "DRS KAUCJA", "1,00", "OPAKOWANIA ZWROTNE SUMA", "39,00", "DO ZAPŁATY",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSteadyTiltKeepsSplitCalculationTogether() {
        let fragments = steadyTiltFragments(
            names: [("MLEKO", 0.905), ("SER", 0.890), ("CHLEB", 0.799), ("SOK", 0.709), ("WODA", 0.650), ("MASŁO", 0.553)],
            prices: [("2 × 3,00", 0.913), ("6,00 A", 0.910), ("18,00 A", 0.817), ("24,00 A", 0.727),
                     ("30,00 A", 0.668), ("42,00 A", 0.571)]
        )
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 2 × 3,00 6,00 A", "SER", "18,00 A", "CHLEB", "24,00 A", "SOK",
            "30,00 A", "WODA", "42,00 A", "MASŁO",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSteadyTiltRefusesNearTieWithAnotherPurchaseLabel() {
        // At the fitted slope of 0.07, the different x positions leave only
        // 0.0016 between the projected first two labels, below the 0.0025 margin.
        let fragments = steadyTiltFragments(
            names: [("CHLEB", 0.799), ("SOK", 0.709), ("WODA", 0.650), ("MASŁO", 0.553)],
            prices: [
                ("11,00 A", 0.9322), ("12,00 A", 0.9306), ("18,00 A", 0.8389),
                ("24,00 A", 0.7489), ("30,00 A", 0.6899), ("42,00 A", 0.5929),
            ]
        ) + [
            TextFragment(text: "MLEKO", box: CGRect(x: 0.24, y: 0.890, width: 0.16, height: 0.02)),
            TextFragment(text: "SER", box: CGRect(x: 0.02, y: 0.873, width: 0.16, height: 0.02)),
        ]
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "11,00 A 12,00 A", "MLEKO", "SER", "18,00 A", "CHLEB", "24,00 A", "SOK",
            "30,00 A", "WODA", "42,00 A", "MASŁO",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSplitCalculationDoesNotHideAmountBandedWithNeighbour() {
        // CHLEB's amount is absent from the observations. SER's shifted price
        // is the only amount in CHLEB's band, giving it the shape of a purchase.
        let fragments = splitColumn().filter { $0.text != "18,00 A" }.map { fragment in
            guard fragment.text == "12,00 A" else { return fragment }
            let box = fragment.box.offsetBy(dx: 0, dy: 0.833 - fragment.box.minY)
            return TextFragment(text: fragment.text, box: box)
        }
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 2 × 3,00 6,00 A", "SER", "CHLEB 12,00 A", "SOK 24,00 A",
            "DRS KAUCJA PUSZKA", "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSplitCalculationDoesNotHideUnpricedTrailingPurchase() {
        let ordering = ReceiptLineOrdering.ordering(from: splitColumnWithUnpricedTrailingPurchase())
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 2 × 3,00 6,00 A", "SER 12,00 A", "CHLEB 24,00 A", "SOK",
            "DRS KAUCJA PUSZKA", "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSplitCalculationChecksPastNonItemsForUnpricedTrailingPurchase() {
        let separators = [
            "OPUST CHLEB", "SUMA OPUSTÓW", "DRS KAUCJA", "OPAKOWANIA ZWROTNE SUMA",
            "SUMA PLN", "OPAKOWANIA ZWROTNE WYDANIA",
        ]
        for name in separators {
            let separator = TextFragment(text: name, box: CGRect(x: 0.08, y: 0.8243, width: 0.26, height: 0.01))
            let ordering = ReceiptLineOrdering.ordering(from: splitColumnWithUnpricedTrailingPurchase() + [separator])
            XCTAssertEqual(ordering.lines.map(\.text), [
                "MLEKO 2 × 3,00 6,00 A", "SER 12,00 A", "CHLEB 24,00 A", name, "SOK",
                "DRS KAUCJA PUSZKA", "OPAKOWANIA ZWROTNE SUMA",
            ], name)
            XCTAssertTrue(ordering.needsReview, name)
        }
    }

    func testSplitCalculationChecksPastDiscountForUnpricedLeadingPurchase() {
        let first = TextFragment(text: "MASŁO", box: CGRect(x: 0.08, y: 0.895, width: 0.26, height: 0.01))
        let discount = TextFragment(text: "OPUST MASŁO", box: CGRect(x: 0.08, y: 0.881, width: 0.26, height: 0.01))
        let ordering = ReceiptLineOrdering.ordering(from: [first, discount] + splitColumn())
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MASŁO", "OPUST MASŁO", "MLEKO 2 × 3,00 6,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "SOK 24,00 A", "DRS KAUCJA PUSZKA", "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSplitCalculationDoesNotHideUnpricedLeadingPurchase() {
        let first = TextFragment(text: "MASŁO", box: CGRect(x: 0.08, y: 0.881, width: 0.26, height: 0.01))
        let ordering = ReceiptLineOrdering.ordering(from: [first] + splitColumn())
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MASŁO", "MLEKO 2 × 3,00 6,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "SOK 24,00 A", "DRS KAUCJA PUSZKA", "OPAKOWANIA ZWROTNE SUMA",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testSteadyFitRefusesToLeaveRequiredDepositUnpriced() {
        let ordering = ReceiptLineOrdering.ordering(from: depositBesidePurchase(tilt: 0.03))
        XCTAssertEqual(ordering.lines.map(\.text), [
            "11,00 A", "MLEKO", "12,00 A", "SER", "18,00 A", "CHLEB",
            "WODA 0,50", "DRS KAUCJA", "24,00 A", "SOK", "42,00 A", "MASŁO",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testBandedPricesRequestReviewWhenRequiredDepositIsUnpriced() {
        let ordering = ReceiptLineOrdering.ordering(from: depositBesidePurchase(tilt: 0))
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 0,50", "DRS KAUCJA", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testBandedDepositCalculationOnPurchaseRequestsReview() {
        let fragments = depositBesidePurchase(tilt: 0, amount: "2 * 0,50 1,00")
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 2 * 0,50 1,00", "DRS KAUCJA", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testBandedSplitVATDoesNotHideUnpricedDeposit() {
        let vat = TextFragment(text: "A", box: CGRect(x: 0.83, y: 0.698, width: 0.014, height: 0.02))
        let ordering = ReceiptLineOrdering.ordering(from: depositBesidePurchase(tilt: 0) + [vat])
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 0,50 A", "DRS KAUCJA", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertTrue(ordering.needsReview)
    }

    func testBandedBareAmountNearUnpricedSubtotalOrTotalRequestsReview() {
        for label in ["OPAKOWANIA ZWROTNE SUMA", "SUMA PLN", "DO ZAPŁATY"] {
            let fragments = depositBesidePurchase(tilt: 0, label: label)
            let ordering = ReceiptLineOrdering.ordering(from: fragments)
            XCTAssertEqual(ordering.lines.map(\.text), [
                "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
                "WODA 0,50", label, "SOK 24,00 A", "MASŁO 42,00 A",
            ])
            XCTAssertTrue(ordering.needsReview, label)
        }
    }

    func testBandedSignedAmountNearUnpricedDiscountRequestsReview() {
        for label in ["OPUST WODA", "SUMA OPUSTÓW"] {
            let fragments = depositBesidePurchase(tilt: 0, label: label, amount: "-0,50")
            let ordering = ReceiptLineOrdering.ordering(from: fragments)
            XCTAssertEqual(ordering.lines.map(\.text), [
                "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
                "WODA -0,50", label, "SOK 24,00 A", "MASŁO 42,00 A",
            ])
            XCTAssertTrue(ordering.needsReview, label)
        }
    }

    func testBandedVATDiscountOnPurchaseRequestsReview() {
        for label in ["OPUST WODA", "SUMA OPUSTÓW"] {
            let ordering = ReceiptLineOrdering.ordering(
                from: depositBesidePurchase(tilt: 0, label: label, amount: "-0,50 A")
            )
            XCTAssertEqual(ordering.lines.map(\.text), [
                "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
                "WODA -0,50 A", label, "SOK 24,00 A", "MASŁO 42,00 A",
            ])
            XCTAssertTrue(ordering.needsReview, label)
        }
    }

    func testBandedVATDiscountOnItsOwnRowStaysSettled() {
        let fragments = depositBesidePurchase(tilt: 0, label: "OPUST WODA", amount: "5,00 A")
            + steadyTiltFragments(names: [], prices: [("-1,23 A", 0.660)])
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 5,00 A", "OPUST WODA -1,23 A", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertFalse(ordering.needsReview)
    }

    func testSmallTaxedPriceRequestsReviewOnlyBesideUnpricedDeposit() {
        let fragments = depositBesidePurchase(tilt: 0, amount: "0,50 A")
        let ordering = ReceiptLineOrdering.ordering(from: fragments)
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 0,50 A", "DRS KAUCJA", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertTrue(ordering.needsReview)

        let depositAmount = steadyTiltFragments(names: [], prices: [("1,00", 0.660)])
        let settled = ReceiptLineOrdering.ordering(from: fragments + depositAmount)
        XCTAssertEqual(settled.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 0,50 A", "DRS KAUCJA 1,00", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertFalse(settled.needsReview)
    }

    func testOrdinaryTaxedBandsRetainLegacyEdgeBehaviour() {
        let ordering = ReceiptLineOrdering.ordering(from: depositBesidePurchase(tilt: 0, label: "KAWA", amount: "0,50 A"))
        XCTAssertEqual(ordering.lines.map(\.text), [
            "MLEKO 11,00 A", "SER 12,00 A", "CHLEB 18,00 A",
            "WODA 0,50 A", "KAWA", "SOK 24,00 A", "MASŁO 42,00 A",
        ])
        XCTAssertFalse(ordering.needsReview)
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

    private func splitColumnWithUnpricedTrailingPurchase() -> [TextFragment] {
        splitColumn().filter { $0.text != "18,00 A" }.map { fragment in
            guard fragment.text == "24,00 A" else { return fragment }
            let box = fragment.box.offsetBy(dx: 0, dy: 0.832 - fragment.box.minY)
            return TextFragment(text: fragment.text, box: box)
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

    private func steadyTiltFragments(
        names: [(String, CGFloat)], prices: [(String, CGFloat)]
    ) -> [TextFragment] {
        names.map { text, y in
            TextFragment(text: text, box: CGRect(x: 0.08, y: y - 0.01, width: 0.26, height: 0.02))
        } + prices.map { text, y in
            let isQuantity = text == "2 × 3,00"
            let box = CGRect(x: isQuantity ? 0.51 : 0.745, y: y - 0.01, width: isQuantity ? 0.086 : 0.07, height: 0.02)
            return TextFragment(text: text, box: box)
        }
    }

    private func depositBesidePurchase(
        tilt: CGFloat, label: String = "DRS KAUCJA", amount: String = "0,50"
    ) -> [TextFragment] {
        // The five taxed amounts share the same run. Only the bare amount
        // lands beside WODA, close enough to be accepted as its price.
        let rise = tilt * 0.57
        return steadyTiltFragments(
            names: [
                ("MLEKO", 0.945), ("SER", 0.870), ("CHLEB", 0.795), ("WODA", 0.700),
                (label, 0.660), ("SOK", 0.600), ("MASŁO", 0.530),
            ],
            prices: [
                ("11,00 A", 0.945 + rise), ("12,00 A", 0.870 + rise), ("18,00 A", 0.795 + rise),
                (amount, 0.708), ("24,00 A", 0.600 + rise), ("42,00 A", 0.530 + rise),
            ]
        )
    }
}

private struct SlopeFixtureRecognizer: ReceiptTextRecognizing {
    let fragments: [TextFragment]

    func recognize(_: CGImage) async throws -> [TextFragment] { fragments }
}
