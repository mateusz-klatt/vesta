import CoreGraphics
import XCTest
@testable import Vesta

final class ReceiptSlopeObservationTests: XCTestCase {
    func testRotatedObservationEdgesKeepPricesOnTheirRows() {
        // The price centres move down by more than one raw row pitch.
        let angle = -4 * CGFloat.pi / 180
        let nameX: CGFloat = 0.17
        let priceX: CGFloat = 0.83
        let baselines: [CGFloat] = [0.800, 0.772, 0.738, 0.708, 0.674, 0.650, 0.619, 0.594]
        let expected = baselines.indices.map { "ITEM\($0) \(10 + $0),95" }
        let fragments = baselines.enumerated().flatMap { index, baseline in
            func observation(_ text: String, x: CGFloat, width: CGFloat, slope: CGFloat?) -> TextFragment {
                let y = baseline + tan(angle) * (x - 0.5)
                return TextFragment(
                    text: text, box: CGRect(x: x - width / 2, y: y - 0.006, width: width, height: 0.012),
                    rowSlope: slope
                )
            }
            return [
                observation("\(10 + index),95", x: priceX, width: 0.08, slope: nil),
                observation("ITEM\(index)", x: nameX, width: 0.18, slope: tan(angle)),
            ]
        }
        let result = ReceiptLineOrdering.ordering(from: Array(fragments.reversed()))
        XCTAssertEqual(result.lines.map(\.text), expected)
        XCTAssertFalse(result.needsReview)
    }

    func testProgressiveFallbackPairsOneHundredTwelveRows() throws {
        let rowCount = 112
        let aspectRatio: CGFloat = 3.6
        let labelX: CGFloat = 0.08
        let labelWidth: CGFloat = 0.24
        let priceX: CGFloat = 0.77
        let priceWidth: CGFloat = 0.08
        let run = priceX + priceWidth / 2 - labelX - labelWidth / 2
        let height: CGFloat = 0.004 / aspectRatio
        var y: CGFloat = 0.90
        var fragments: [TextFragment] = []
        var expected: [String] = []
        for index in 0..<rowCount {
            let degrees = 2 + 2 * CGFloat(index) / CGFloat(rowCount - 1)
            let rise = tan(degrees * .pi / 180) * run / aspectRatio
            let name = "ITEM\(index)"
            let amount = "\(10 + index),95 A"
            let labelBox = CGRect(x: labelX, y: y, width: labelWidth, height: height)
            let priceBox = CGRect(x: priceX, y: y + rise, width: priceWidth, height: height)
            fragments.append(TextFragment(text: name, box: labelBox))
            fragments.append(TextFragment(text: amount, box: priceBox))
            expected.append("\(name) \(amount)")
            // A single tilt cannot align both ends of the dense column.
            let pitch = rise / 2.5
            y -= pitch * (index.isMultiple(of: 2) ? 0.84 : 1.16)
        }
        let observations = Array(fragments.reversed())
        var measured: ReceiptLineOrdering.Ordering?
        measure(metrics: [XCTClockMetric()]) {
            measured = ReceiptLineOrdering.ordering(from: observations, imageAspectRatio: aspectRatio)
        }
        let result = try XCTUnwrap(measured)
        XCTAssertEqual(result.lines.map(\.text), expected)
        XCTAssertFalse(result.needsReview)
    }

    @MainActor
    func testProgressivePriceRowCrossesATileCutInTwoDifferentPhotoCrops() async throws {
        let width = 260
        let crops = [0..<1_030, 490..<1_450]
        let purchases = (0..<33).map { index -> (name: Observation, amount: Observation) in
            let progress = CGFloat(index) / 32
            let name = Observation(
                text: "ITEM\(index)", row: CGFloat(34 + index * 43 + [0, 2, -2, 3, 4, 4, -4][index % 7]),
                x: 0.03 + 0.07 * CGFloat(index % 5), width: 0.13
            )
            let amountX: CGFloat = 0.82
            let amountWidth: CGFloat = 0.10
            let run = (amountX + amountWidth / 2 - name.x - name.width / 2) * CGFloat(width)
            let rise = tan((2 + 2 * progress) * .pi / 180) * run
            let amount = Observation(text: "\(10 + index),95", row: name.row - rise, x: amountX, width: amountWidth)
            return (name, amount)
        }
        let upperStrips = ReceiptOCRStrip.plan(width: width, height: crops[0].count)
        let overlap = crops[1].lowerBound..<crops[0].upperBound
        let crossesCut = purchases.contains { name, amount in
            [name, amount].allSatisfy { $0.fragment(in: overlap) != nil }
                && zip(upperStrips, upperStrips.dropFirst()).contains { upper, lower in
                    let cut = upper.ownedRows.upperBound
                    return amount.row < cut && cut < name.row && [name, amount].allSatisfy {
                        $0.fragment(in: upper.rows) != nil && $0.fragment(in: lower.rows) != nil
                    }
                }
        }
        XCTAssertTrue(crossesCut, "The two fragments must straddle a tile cut inside the photo overlap")

        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: crops[1].upperBound, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        let source = try XCTUnwrap(context.makeImage())
        let photos = try crops.map { crop in
            try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: crop.lowerBound, width: width, height: crop.count)))
        }
        let observations = purchases.flatMap { [$0.name, $0.amount] }
        let result = try await ReceiptPhotoRecognition.read(
            pageCount: photos.count, loadPage: { photos[$0] },
            recognizer: TiledObservations(crops: crops, observations: observations),
            translate: { _, _ in CGAffineTransform(translationX: 0, y: -490) }
        )

        XCTAssertEqual(result.text.split(whereSeparator: \.isWhitespace).map(String.init).sorted(),
                       observations.map(\.text).sorted(), "Every name and price must appear once")
        let expected = purchases.map { "\($0.name.text) \($0.amount.text)" }.joined(separator: "\n")
        if result.text != expected {
            XCTAssertNotNil(result.overlapReview, "Unresolved pairing must reach receipt review")
        }
    }

    private struct Observation: Sendable {
        let text: String
        let row: CGFloat
        let x: CGFloat
        let width: CGFloat

        func fragment(in crop: Range<Int>) -> TextFragment? {
            let halfHeight: CGFloat = 4.5
            guard row - halfHeight >= CGFloat(crop.lowerBound), row + halfHeight <= CGFloat(crop.upperBound) else {
                return nil
            }
            let height = CGFloat(crop.count)
            return TextFragment(text: text, box: CGRect(
                x: x, y: (CGFloat(crop.upperBound) - row - halfHeight) / height, width: width, height: 2 * halfHeight / height
            ))
        }
    }

    private struct TiledObservations: ReceiptTextRecognizing {
        let crops: [Range<Int>]
        let observations: [Observation]

        func recognize(_ image: CGImage) async throws -> [TextFragment] {
            guard let crop = crops.first(where: { $0.count == image.height }) else { return [] }
            // Inject only Vision's observations. The real OCR path maps and
            // merges the overlapping strips before photo stitching sees them.
            let strips = ReceiptOCRStrip.plan(width: image.width, height: image.height)
            let fragments = strips.map { strip in
                let sourceRows = (crop.lowerBound + strip.rows.lowerBound)..<(crop.lowerBound + strip.rows.upperBound)
                return observations.reversed().compactMap { $0.fragment(in: sourceRows) }
            }
            let readings = StripReadings(fragments: fragments)
            return try await VisionReceiptRecognizer().recognize(image, using: { _ in await readings.next() })
        }
    }

    private actor StripReadings {
        let fragments: [[TextFragment]]
        private var index = 0

        init(fragments: [[TextFragment]]) { self.fragments = fragments }

        func next() -> [TextFragment] {
            let result = fragments[index]
            index = (index + 1) % fragments.count
            return result
        }
    }
}
