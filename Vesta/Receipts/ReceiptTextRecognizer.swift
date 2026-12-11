import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

/// One recognised text fragment with its Vision bounding box (normalised,
/// origin bottom-left — Vision's convention).
struct TextFragment: Equatable, Sendable {
    let text: String
    let box: CGRect
    /// Rise over run of the upper text edge in normalised image coordinates.
    let rowSlope: CGFloat?

    var hasFiniteBox: Bool {
        box.origin.x.isFinite && box.origin.y.isFinite
            && box.size.width.isFinite && box.size.height.isFinite
            && box.size.width >= 0 && box.size.height >= 0
            && box.maxX.isFinite && box.maxY.isFinite
    }

    init(text: String, box: CGRect, rowSlope: CGFloat? = nil) {
        self.text = text
        self.box = box
        self.rowSlope = rowSlope
    }
}

/// Puts Vision's fragments back into reading order. Vision returns boxes in no
/// particular order, and a receipt line often comes back as several fragments
/// (name on the left, price on the right). hestia's parser is line-based, so we
/// group fragments into horizontal bands by their vertical centre, top band
/// first, and read each band left to right.
enum ReceiptLineOrdering {
    /// Fragments whose centres are within this fraction of the median fragment
    /// height belong to the same line.
    static let bandTolerance: CGFloat = 0.5
    private static let slopeNeighborhood: CGFloat = 0.075
    private static let priceColumnTolerance: CGFloat = 0.03
    private static let smallTaxedDepositLimit: Decimal = 1

    struct Ordering {
        let lines: [TextFragment]
        let needsReview: Bool
    }

    static func lines(from fragments: [TextFragment], imageAspectRatio: CGFloat = 1) -> [String] {
        ordering(from: fragments, imageAspectRatio: imageAspectRatio).lines.map(\.text)
    }

    static func ordering(from fragments: [TextFragment], imageAspectRatio: CGFloat = 1) -> Ordering {
        var usable: [TextFragment] = []
        var held: [TextFragment] = []
        var invalidSlope = false
        for fragment in fragments {
            let text = fragment.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard fragment.hasFiniteBox else {
                held.append(TextFragment(text: text, box: .zero))
                continue
            }
            let slope = fragment.rowSlope.flatMap { $0.isFinite ? $0 : nil }
            invalidSlope = invalidSlope || (fragment.rowSlope != nil && slope == nil)
            usable.append(TextFragment(text: text, box: fragment.box, rowSlope: slope))
        }
        guard !usable.isEmpty else { return Ordering(lines: held, needsReview: !held.isEmpty) }

        let heights = usable.map(\.box.height).sorted()
        let verticalScale = ReceiptOCRStrip.orderingScale(forAspectRatio: imageAspectRatio)
        let tolerance = max(heights[heights.count / 2] * bandTolerance, 0.002 * verticalScale)
        let text = usable.map(\.text)
        let centers = alignRows(usable, verticalScale: verticalScale)
        let discountOrdering = discountRows(in: usable, text: text, centers: centers, tolerance: tolerance)
        // A column fit cannot override an ambiguity found by the discount repair.
        let repair = discountOrdering.hasRefusedRepair ? (rows: discountOrdering.rows, needsReview: true) : curvedRows(
            in: usable, text: text, bands: discountOrdering.rows, centers: centers,
            tolerance: tolerance, verticalScale: verticalScale
        )
        let lines = repair.rows.map { row in
            let ordered = row.sorted { usable[$0].box.minX < usable[$1].box.minX }
            // Anchor on the label at photo seams, even if a price sits a row lower.
            return TextFragment(text: ordered.map { text[$0] }.joined(separator: " "), box: usable[ordered[0]].box)
        }
        return Ordering(lines: lines + held, needsReview: invalidSlope || !held.isEmpty || repair.needsReview)
    }

    private static func bands(at centers: [CGFloat], tolerance: CGFloat) -> [[Int]] {
        // Top of the page first: Vision's y grows upwards.
        let sorted = centers.indices.sorted { centers[$0] > centers[$1] }
        var bands: [[Int]] = []
        var bandMid: CGFloat = 0
        for index in sorted {
            if let last = bands.indices.last, abs(centers[index] - bandMid) <= tolerance {
                bands[last].append(index)
                bandMid = bands[last].reduce(0) { $0 + centers[$1] } / CGFloat(bands[last].count)
            } else {
                bands.append([index])
                bandMid = centers[index]
            }
        }
        return bands
    }

    private static func isSignedPrice(_ text: String) -> Bool {
        guard text.first == "-" || text.first == "−" else { return false }
        return text.wholeMatch(of: #/^[-−][0-9]{1,9}[.,][0-9]{2}(?:\s*P[L1IŁ]N)?(?:\s*[A-G])?$/#.ignoresCase()) != nil
    }

    private static var amountTail: Regex<Substring> {
        #/(?:^|\s)[+−-]?[0-9]{1,9}[.,][0-9]{2}(?:\s*P[L1IŁ]N)?(?:\s*[A-G])?$/#.ignoresCase()
    }

    private static func hasAmountTail(_ text: String) -> Bool {
        text.firstMatch(of: amountTail) != nil
    }

    private static var discountName: Regex<(Substring, Substring?)> {
        #/^(?:[O0U]PU[S5]T|RABAT)(?:\s+(.+))?$/#.ignoresCase()
    }

    private static func isBareDiscountLabel(_ text: String) -> Bool {
        text.wholeMatch(of: discountName) != nil && !hasAmountTail(text)
    }

    private static func discountRows(
        in fragments: [TextFragment], text: [String], centers: [CGFloat], tolerance: CGFloat
    ) -> (rows: [[Int]], hasRefusedRepair: Bool) {
        var positions = centers
        let originalRows = bands(at: positions, tolerance: tolerance)
        var rows = originalRows
        var hasRefusedRepair = false
        let signedPrices = text.indices.filter { isSignedPrice(text[$0]) }
        guard !signedPrices.isEmpty else { return (rows, false) }
        let singletonRows = Set(originalRows.filter { $0.count == 1 }.map { $0[0] })

        let discountPrefix = #/^(?:[O0U]PU[S5]T|RABAT)\b/#.ignoresCase()
        let calculation = #/^(?:[0-9]{1,6}(?:[.,][0-9]{1,4})?|I(?=\s*SZT\b))\s*(?:L|SZT|KG|G|M)?\s*[*×X=]\s*[0-9]{1,9}[.,][0-9]{2}\s+[0-9]{1,9}[.,][0-9]{2}(?:\s*P[L1IŁ]N)?(?:\s*[A-G])?$/#.ignoresCase()
        let boxes = fragments.map(\.box)
        let discountLabels = text.indices.filter { isBareDiscountLabel(text[$0]) }
        func rawAligned(_ label: Int, with amount: Int) -> Bool {
            boxes[label].maxX <= boxes[amount].minX && abs(boxes[amount].midY - boxes[label].midY) <= tolerance
        }

        for row in originalRows where row.count == 2 {
            let ordered = row.sorted { boxes[$0].minX < boxes[$1].minX }
            let label = ordered[0], item = ordered[1]
            guard discountLabels.contains(label),
                  text[item].wholeMatch(of: calculation) != nil,
                  boxes[label].maxX <= boxes[item].minX,
                  abs(boxes[label].midY - boxes[item].midY) > tolerance else { continue }
            let signedInColumn = signedPrices.filter { candidate in
                rawAligned(label, with: candidate)
                    && abs(boxes[candidate].maxX - boxes[item].maxX) <= priceColumnTolerance
            }
            // A conflict needs raw geometric support. An already grouped signed
            // amount still counts as evidence but cannot be moved by this repair.
            guard !signedInColumn.isEmpty else { continue }
            if signedInColumn.count > 1 { hasRefusedRepair = true }
            let signed = signedInColumn.filter { singletonRows.contains($0) }
            guard signed.count == 1, let discount = signed.first,
                  !discountLabels.contains(where: { $0 != label && rawAligned($0, with: discount) }),
                  rows.contains([discount]) else {
                hasRefusedRepair = true
                continue
            }

            // The adjusted centers disagree with the raw boxes here. Use the
            // measured offsets from the label for this pair only.
            var proposed = positions
            for index in [item, discount] {
                proposed[index] = positions[label] + (boxes[index].midY - boxes[label].midY)
            }
            let columnAmounts = boxes.indices.filter {
                abs(boxes[$0].maxX - boxes[item].maxX) <= priceColumnTolerance
                    && hasAmountTail(text[$0])
            }
            guard columnAmounts.sorted(by: { positions[$0] > positions[$1] }) ==
                    columnAmounts.sorted(by: { proposed[$0] > proposed[$1] }) else {
                hasRefusedRepair = true
                continue
            }

            let candidate = bands(at: proposed, tolerance: tolerance)
            func otherRows(_ groups: [[Int]]) -> [[Int]] {
                groups.map { row in row.filter { $0 != item && $0 != discount } }.filter { !$0.isEmpty }
            }
            guard candidate.contains(where: { $0.count == 2 && $0.contains(label) && $0.contains(discount) }),
                  let itemRow = candidate.first(where: { $0.contains(item) }),
                  itemRow.allSatisfy({
                      $0 == item || (
                          boxes[$0].maxX <= boxes[item].minX
                              && abs(boxes[$0].midY - boxes[item].midY) <= tolerance
                              && !hasAmountTail(text[$0])
                              && text[$0].firstMatch(of: discountPrefix) == nil
                      )
                  }),
                  otherRows(rows) == otherRows(candidate) else {
                hasRefusedRepair = true
                continue
            }
            positions = proposed
            rows = candidate
        }
        return (rows, hasRefusedRepair)
    }

    private struct PriceCandidate {
        let label: Int
        let rise: CGFloat
        let run: CGFloat

        func residual(at slope: CGFloat) -> CGFloat {
            abs(rise - slope * run)
        }
    }

    /// The two columns can drift apart by a full line on a crumpled receipt.
    /// Pair each price with the nearest name along a tilt, then test that pair
    /// against a baseline interpolated from its neighbours. A steady skew is
    /// one tilt. When the price column walks down the slip — a few degrees,
    /// sometimes with a mild curve — no single tilt is a monotone pairing, so
    /// the same fit is tried again with a slope that changes linearly from the
    /// top of the price column to the bottom. A price with no name inside that
    /// window stays on its own line. Keep the preceding bands and discount
    /// repairs when the columns do not support a unique assignment, including
    /// a short receipt that does not have enough rows to fit a slope.
    private static func curvedRows(
        in fragments: [TextFragment], text: [String], bands: [[Int]], centers: [CGFloat],
        tolerance: CGFloat, verticalScale: CGFloat
    ) -> (rows: [[Int]], needsReview: Bool) {
        let rightAmount = #/^(?=[+−-]?[0-9]|I(?=\s*SZT\b)).*[0-9][.,][0-9]{2}(?:\s*P[L1IŁ]N)?(?:\s*[A-G])?$/#.ignoresCase()
        let quantityOnly = #/^(?:[0-9]{1,6}(?:[.,][0-9]{1,4})?|I(?=\s*SZT\b))\s*(?:L|SZT|KG|G|M)?\s*[*×X=]\s*[0-9]{1,9}[.,][0-9]{2,4}(?:\s*P[L1IŁ]N)?(?:\s*[A-G])?$/#.ignoresCase()
        let vatLetter = #/^[A-G]$/#.ignoresCase()
        let taxedAmount = #/[0-9][.,][0-9]{2}(?:\s*P[L1IŁ]N)?\s*[A-G]$/#.ignoresCase()
        let lineTotal = #/^[0-9]{1,9}[.,][0-9]{2}(?:\s*P[L1IŁ]N)?(?:\s*[A-G])?$/#.ignoresCase()
        let boxes = fragments.map(\.box)
        let active = Set(bands.flatMap { $0 })
        let ordered = boxes.indices.filter { active.contains($0) }.sorted { boxes[$0].midY > boxes[$1].midY }
        let quantities = Set(ordered.filter {
            boxes[$0].minX >= 0.45 && text[$0].wholeMatch(of: quantityOnly) != nil
        })
        let columnAmounts = ordered.filter {
            boxes[$0].minX >= 0.45 && !quantities.contains($0) && text[$0].wholeMatch(of: rightAmount) != nil
        }
        let labels = ordered.filter { boxes[$0].minX < 0.45 && text[$0].contains(where: \.isLetter) }
        let columnAmountSet = Set(columnAmounts)
        let labelSet = Set(labels)

        guard !columnAmounts.isEmpty || !quantities.isEmpty else { return (bands, false) }

        let roles = labelRoles(labels.map { text[$0] })
        let depositLabels = labels.indices.filter { roles[$0] == .deposit }
        let labelIndexByFragment = Dictionary(uniqueKeysWithValues: labels.enumerated().map { ($0.element, $0.offset) })
        let slopeWindow = 0.14 * verticalScale
        func insideColumnWindow(rise: CGFloat, run: CGFloat, labelRight: CGFloat, priceLeft: CGFloat) -> Bool {
            run > 0 && labelRight <= priceLeft && abs(rise) <= slopeWindow * run
        }
        func plausible(_ price: Int, for label: Int) -> Bool {
            let name = boxes[label], amount = boxes[price]
            return insideColumnWindow(rise: amount.midY - name.midY, run: amount.midX - name.midX,
                                      labelRight: name.maxX, priceLeft: amount.minX)
        }

        let hasDetachedAmount = bands.contains { row in
            let prices = row.filter { columnAmountSet.contains($0) }
            guard !prices.isEmpty else { return false }
            let names = row.filter { labelSet.contains($0) }
            guard prices.count == 1, names.count == 1 else { return true }
            return abs(centers[prices[0]] - centers[names[0]]) > tolerance
                && abs(boxes[prices[0]].midY - boxes[names[0]].midY) > tolerance
        }
        var vatByAmount: [Int: Int] = [:]
        if !depositLabels.isEmpty || (hasDetachedAmount && quantities.isEmpty) {
            for row in bands {
                let letters = row.filter { boxes[$0].minX >= 0.45 && text[$0].wholeMatch(of: vatLetter) != nil }
                guard letters.count == 1 else { continue }
                let vat = letters[0]
                let prices = row.filter {
                    columnAmountSet.contains($0) && text[$0].firstMatch(of: taxedAmount) == nil
                        && boxes[$0].maxX <= boxes[vat].minX
                        && boxes[vat].minX - boxes[$0].maxX <= 0.07
                        && abs(centers[vat] - centers[$0]) <= tolerance
                }
                if prices.count == 1 { vatByAmount[prices[0]] = vat }
            }
        }

        let bareAmount = Self.bareAmount
        let depositCalculation = Self.depositCalculation
        let unsignedOwners = labels.indices.filter { roles[$0].couldOwnUntaxedNonItemAmount }
        let signedOwners = labels.indices.filter { roles[$0].takesDiscount }
        let competingOwners: [(price: Int, labels: [Int], requiresUnpricedDeposit: Bool)] = columnAmounts.compactMap { price in
            let reading = text[price]
            let negative = reading.first == "-" || reading.first == "−"
            var owners = negative ? signedOwners : unsignedOwners
            guard !owners.isEmpty else { return nil }
            // A printed VAT letter does not change the ownership of a
            // discount. For positive prices it normally excludes untaxed
            // roles, with a review-only exception for small deposit amounts.
            let requiresUnpricedDeposit = !negative && reading.firstMatch(of: taxedAmount) != nil
            if requiresUnpricedDeposit {
                guard !depositLabels.isEmpty else { return nil }
                let number = reading.dropLast().trimmingCharacters(in: .whitespaces)
                guard let amount = depositDecimal(number.wholeMatch(of: bareAmount)?.1),
                      amount > 0, amount <= smallTaxedDepositLimit else { return nil }
                owners = depositLabels
            }
            let nearby = owners.filter { plausible(price, for: labels[$0]) }
            return nearby.isEmpty ? nil : (price, nearby, requiresUnpricedDeposit)
        }

        func amountOwnershipNeedsReview(in rows: [[Int]]) -> Bool {
            guard !unsignedOwners.isEmpty || !signedOwners.isEmpty else { return false }
            var settled: [Int: Int] = [:]
            var depositValues: [Decimal] = []
            var subtotals: [(label: Int, price: Int, value: Decimal)] = []
            var itemPrices: Set<Int> = []
            for row in rows {
                let names = row.compactMap { labelIndexByFragment[$0] }
                let prices = row.filter { columnAmountSet.contains($0) }
                if names.contains(where: { roles[$0] == .item }) {
                    itemPrices.formUnion(prices)
                }
                guard names.count == 1, prices.count == 1, let name = names.first,
                      let price = prices.first else { continue }
                switch roles[name] {
                case .discount, .discountTotal:
                    if isSignedPrice(text[price]) { settled[name] = price }
                case .deposit:
                    let bare = text[price].wholeMatch(of: bareAmount)?.1
                    if vatByAmount[price] == nil,
                       let value = depositDecimal(bare ?? text[price].wholeMatch(of: depositCalculation)?.1) {
                        settled[name] = price
                        depositValues.append(value)
                    }
                case .depositTotal:
                    if vatByAmount[price] == nil, let value = depositDecimal(text[price].wholeMatch(of: bareAmount)?.1) {
                        subtotals.append((name, price, value))
                    }
                case .total:
                    if vatByAmount[price] == nil, text[price].wholeMatch(of: bareAmount) != nil {
                        settled[name] = price
                    }
                case .item, .footer, .other:
                    break
                }
            }
            if subtotals.count == 1, let subtotal = subtotals.first,
               !depositLabels.isEmpty, depositValues.count == depositLabels.count {
                guard depositValues.reduce(0, +) == subtotal.value else { return true }
                settled[subtotal.label] = subtotal.price
            }
            let settledPrices = Set(settled.values)
            return competingOwners.contains { price, owners, requiresUnpricedDeposit in
                if settledPrices.contains(price) { return false }
                let hasUnpricedOwner = owners.contains { settled[$0] == nil }
                if itemPrices.contains(price) { return !requiresUnpricedDeposit || hasUnpricedOwner }
                return !requiresUnpricedDeposit && hasUnpricedOwner
                    && labels.indices.contains { roles[$0] == .item && plausible(price, for: labels[$0]) }
            }
        }

        if !quantities.isEmpty {
            // Split calculations stay in their band. A missed label or an
            // inconsistent slope still needs review, even if every visible
            // price happens to be beside exactly one name.
            var paired: [Int: Int] = [:]
            for row in bands {
                let prices = row.filter { columnAmountSet.contains($0) }
                let units = row.filter { quantities.contains($0) }
                guard !prices.isEmpty || !units.isEmpty else { continue }
                let names = row.filter { labelSet.contains($0) }
                guard names.count == 1, prices.count == 1 else { return (bands, true) }
                let price = prices[0]
                if !units.isEmpty {
                    guard units.count == 1, text[price].wholeMatch(of: lineTotal) != nil,
                          boxes[units[0]].maxX <= boxes[price].minX else { return (bands, true) }
                }
                paired[names[0]] = price
            }
            let pricedNames = labels.indices.filter { paired[labels[$0]] != nil }
            guard let first = pricedNames.first, let last = pricedNames.last else { return (bands, true) }
            guard (first...last).allSatisfy({ roles[$0] != .item || paired[labels[$0]] != nil }) else {
                return (bands, true)
            }
            let pricedItems = pricedNames.filter { roles[$0] == .item }
            if let firstItem = pricedItems.first, let lastItem = pricedItems.last {
                // The nearest purchase or recognised footer ends each walk.
                // Test the purchase against the edge price's own window;
                // intervening labels can have different horizontal runs.
                let before = roles.indices.prefix(firstItem).reversed().first { roles[$0].endsPurchaseEdgeScan }
                let after = roles.indices.dropFirst(lastItem + 1).first { roles[$0].endsPurchaseEdgeScan }
                for (edge, row) in [(firstItem, before), (lastItem, after)] {
                    if let row, roles[row] == .item,
                       let price = paired[labels[edge]], plausible(price, for: labels[row]) {
                        return (bands, true)
                    }
                }
            }
            let slopes = paired.compactMap { label, price -> CGFloat? in
                let run = boxes[price].midX - boxes[label].midX
                guard run > 0 else { return nil }
                return (centers[price] - centers[label]) / run
            }.sorted()
            guard slopes.count == paired.count else { return (bands, true) }
            let slope = slopes[slopes.count / 2]
            let consistent = paired.allSatisfy { label, price in
                let run = boxes[price].midX - boxes[label].midX
                return abs(centers[price] - centers[label] - slope * run) <= tolerance
            }
            return (bands, !consistent || amountOwnershipNeedsReview(in: bands))
        }

        guard hasDetachedAmount else { return (bands, amountOwnershipNeedsReview(in: bands)) }

        // A price with no name inside the slope window cannot take part in the
        // fit. Leaving it out keeps the line visible and stops it blocking the
        // prices that do have a neighbour along the column.
        let labelGeometry = labels.map { index in
            let box = boxes[index]
            return (x: box.midX, y: box.midY, right: box.maxX)
        }
        let furthestPrice = columnAmounts.map { boxes[$0].midX }.max() ?? 0
        let leftmostLabel = labelGeometry.map(\.x).min() ?? 0
        let maxRise = slopeWindow * max(0, furthestPrice - leftmostLabel)
        var start = 0
        var end = 0
        let eligible = columnAmounts.compactMap { amount -> (Int, [PriceCandidate])? in
            let price = boxes[amount]
            let x = price.midX, y = price.midY, left = price.minX
            // Both columns are already sorted by y. Slide a conservative
            // window down the label column before checking each exact run.
            while start < labelGeometry.count, labelGeometry[start].y - y > maxRise { start += 1 }
            end = max(start, end)
            while end < labelGeometry.count, y - labelGeometry[end].y <= maxRise { end += 1 }
            let candidates = (start..<end).compactMap { index -> PriceCandidate? in
                let label = labelGeometry[index]
                let run = x - label.x
                let rise = y - label.y
                guard insideColumnWindow(rise: rise, run: run, labelRight: label.right, priceLeft: left)
                else { return nil }
                return PriceCandidate(label: index, rise: rise, run: run)
            }
            return candidates.isEmpty ? nil : (amount, candidates)
        }
        let amounts = eligible.map(\.0)
        let hasOrphan = amounts.count != columnAmounts.count
        // Smaller sets do not constrain a fit well enough to revise a band.
        guard amounts.count >= 4, labels.count >= amounts.count else { return (bands, true) }
        let amountSet = Set(amounts)
        let priceTexts = amounts.map { amount in
            vatByAmount[amount].map { text[amount] + " " + text[$0] } ?? text[amount]
        }
        guard let candidates = compatibleCandidates(eligible.map(\.1), prices: priceTexts, roles: roles) else {
            // Keep the whole deposit section in its original bands. The
            // remaining rows can be repaired only across a clean boundary.
            let isDepositLabel: (Int) -> Bool = { roles[$0] == .deposit || roles[$0] == .depositTotal }
            let depositFragments = Set(labels.indices.filter(isDepositLabel).map { labels[$0] })
            let depositAmounts = eligible.compactMap { price, choices in
                choices.contains { isDepositLabel($0.label) } ? price : nil
            }
            let held = depositFragments.union(depositAmounts)
            guard let split = bands.firstIndex(where: { $0.contains(where: held.contains) }),
                  split > 0 else { return (bands, true) }
            let prefix = Array(bands[..<split])
            let prefixFragments = Set(prefix.flatMap { $0 })
            guard eligible.allSatisfy({ price, choices in
                choices.allSatisfy { prefixFragments.contains(price) == prefixFragments.contains(labels[$0.label]) }
            }) else { return (bands, true) }
            let repaired = curvedRows(in: fragments, text: text, bands: prefix, centers: centers,
                                      tolerance: tolerance, verticalScale: verticalScale)
            return (repaired.rows + bands[split...], true)
        }
        guard candidates.allSatisfy({ !$0.isEmpty }) else { return (bands, true) }
        func error(_ amountIndex: Int, _ labelIndex: Int, slope: CGFloat) -> CGFloat {
            let label = boxes[labels[labelIndex]]
            let amount = boxes[amounts[amountIndex]]
            return abs(amount.midY - label.midY - slope * (amount.midX - label.midX))
        }

        func bestLabel(in candidates: [PriceCandidate], slope: CGFloat) -> Int? {
            var best: Int?
            var residual = CGFloat.infinity
            for candidate in candidates {
                let distance = candidate.residual(at: slope)
                if distance < residual {
                    best = candidate.label
                    residual = distance
                } else if distance == residual {
                    best = nil
                }
            }
            return best
        }

        // A fit is one-to-one and monotone, so a price cannot move past its
        // neighbor or join another purchase sharing the same printed text.
        func monotoneAssignment(candidates: [[PriceCandidate]], slopeAt: (Int) -> CGFloat) -> [Int]? {
            var matches: [Int] = []
            matches.reserveCapacity(amounts.count)
            for index in amounts.indices {
                guard let label = bestLabel(in: candidates[index], slope: slopeAt(index)),
                      label > (matches.last ?? -1) else { return nil }
                matches.append(label)
            }
            return matches
        }

        // Try different starting tilts to find the column correspondences.
        let constantAssignments = Set((-12...12).compactMap { step -> [Int]? in
            let slope = CGFloat(step) * 0.01 * verticalScale
            return monotoneAssignment(candidates: candidates) { _ in slope }
        })

        // The walk is measured on the price column, before any name is chosen.
        func piecewiseAssignments(candidates: [[PriceCandidate]]) -> Set<[Int]> {
            let reachable = Set(candidates.flatMap { $0.map(\.label) })
            guard reachable.count >= amounts.count else { return [] }
            if reachable.count == amounts.count {
                // There is only one increasing assignment that uses every
                // reachable label. It still has to pass all fit checks.
                let matches = reachable.sorted()
                return zip(candidates, matches).allSatisfy { choices, match in
                    choices.contains { $0.label == match }
                } ? [matches] : []
            }
            let topY = boxes[amounts[0]].midY
            let bottomY = boxes[amounts[amounts.count - 1]].midY
            let span = topY - bottomY
            guard span != 0 else { return [] }
            let progress = amounts.map { (topY - boxes[$0].midY) / span }
            let steps = (-12...12).map { CGFloat($0) * 0.01 * verticalScale }
            let lastIndex = amounts.count - 1
            let lastLabels = steps.map { bestLabel(in: candidates[lastIndex], slope: $0) }
            var found: Set<[Int]> = []
            for start in steps {
                guard let first = bestLabel(in: candidates[0], slope: start) else { continue }
                for (end, lastLabel) in zip(steps, lastLabels) {
                    // A seed with too few labels between its endpoints
                    // cannot have a strictly increasing interior.
                    guard let last = lastLabel, last - first >= lastIndex else { continue }
                    if let matches = monotoneAssignment(candidates: candidates, slopeAt: {
                        $0 == lastIndex ? end : start + (end - start) * progress[$0]
                    }) {
                        found.insert(matches)
                    }
                }
            }
            return found
        }

        typealias Fit = (
            matches: [Int], localSlopes: [CGFloat], residuals: [CGFloat], meanResidual: CGFloat, medianSlope: CGFloat
        )
        func score(_ matches: [Int], for amountIndices: [Int]) -> Fit? {
            guard matches.count >= 3 else { return nil }
            let ys = matches.map { boxes[labels[$0]].midY }
            let observedSlopes = zip(matches, amountIndices).compactMap { labelIndex, amountIndex -> CGFloat? in
                let label = boxes[labels[labelIndex]]
                let amount = boxes[amounts[amountIndex]]
                let run = amount.midX - label.midX
                guard run > 0 else { return nil }
                return (amount.midY - label.midY) / run
            }
            guard observedSlopes.count == matches.count else { return nil }

            var localSlopes: [CGFloat] = []
            var residuals: [CGFloat] = []
            for index in matches.indices {
                // Interpolate using the two adjacent rows, or extrapolate
                // from the two closest rows at either end of the column.
                let (first, second) = switch index {
                case 0: (1, 2)
                case ys.count - 1: (index - 2, index - 1)
                default: (index - 1, index + 1)
                }
                let span = ys[second] - ys[first]
                guard span != 0 else { return nil }
                let slope = observedSlopes[first]
                    + (observedSlopes[second] - observedSlopes[first]) * (ys[index] - ys[first]) / span
                guard slope.isFinite else { return nil }
                localSlopes.append(slope)
                residuals.append(error(amountIndices[index], matches[index], slope: slope))
            }
            return (matches, localSlopes, residuals, residuals.reduce(0, +) / CGFloat(matches.count),
                    observedSlopes.sorted()[observedSlopes.count / 2])
        }

        let amountIndexByFragment = Dictionary(uniqueKeysWithValues: amounts.enumerated().map { ($0.element, $0.offset) })
        var bandLabels = Array<Int?>(repeating: nil, count: amounts.count)
        var detached: [Int] = []
        var hasAmbiguousBand = false
        for row in bands {
            let names = row.compactMap { labelIndexByFragment[$0] }
            let prices = row.compactMap { amountIndexByFragment[$0] }
            if names.isEmpty {
                detached += prices
            } else if names.count == 1 {
                for price in prices { bandLabels[price] = names[0] }
            } else if !prices.isEmpty {
                hasAmbiguousBand = true
            }
        }

        /// Predict the slope using only prices the earlier bands did not
        /// pair. A moved banded price cannot supply its own evidence.
        func corroborates(_ fit: Fit, margin: CGFloat, requiresProgression: Bool) -> Bool {
            guard !hasAmbiguousBand else { return false }
            let movesExistingPair = amounts.indices.contains { index in
                bandLabels[index].map { $0 != fit.matches[index] } ?? false
            }
            guard movesExistingPair || requiresProgression else { return true }
            guard detached.count >= 3 else { return false }
            let anchors = detached.map { index in
                let name = boxes[labels[fit.matches[index]]]
                let price = boxes[amounts[index]]
                return (y: name.midY, slope: (price.midY - name.midY) / (price.midX - name.midX))
            }
            let count = CGFloat(anchors.count)
            let meanY = anchors.reduce(0) { $0 + $1.y } / count
            let meanSlope = anchors.reduce(0) { $0 + $1.slope } / count
            let variance = anchors.reduce(0) { sum, anchor in
                let delta = anchor.y - meanY
                return sum + delta * delta
            }
            guard variance > 0 else { return false }
            let trend = anchors.reduce(0) { $0 + ($1.y - meanY) * ($1.slope - meanSlope) } / variance
            if requiresProgression {
                let ys = anchors.map(\.y)
                guard let low = ys.min(), let high = ys.max(),
                      abs(trend * (high - low)) >= 0.01 * verticalScale else { return false }
            }
            return amounts.indices.allSatisfy { index in
                let label = fit.matches[index]
                let slope = meanSlope + trend * (boxes[labels[label]].midY - meanY)
                let residual = error(index, label, slope: slope)
                guard residual <= tolerance else { return false }
                guard let previous = bandLabels[index], previous != label else { return true }
                return error(index, previous, slope: slope) - residual > margin
            }
        }

        // Rank alternatives before checking whether any is safe to apply. A
        // fit with one bad row can still challenge a deceptively smooth shift.
        // A steady tilt that already passes is kept; the piecewise search runs
        // only when that tilt does not produce a unique assignment.
        func repairedRows(from assignments: Set<[Int]>, requiresProgression: Bool) -> [[Int]]? {
            let allAmounts = Array(amounts.indices)
            let fits = assignments.compactMap { score($0, for: allAmounts) }.sorted { $0.meanResidual < $1.meanResidual }
            let margin = tolerance * 0.25
            guard let best = fits.first, abs(best.medianSlope) >= 0.01 * verticalScale,
                  fits.dropFirst().first.map({ $0.meanResidual - best.meanResidual > margin }) ?? true else { return nil }

            // The seed grid can miss a runner-up, including a label currently
            // assigned to a different price. Check every fitted amount.
            for index in allAmounts {
                let match = best.matches[index]
                let slope = best.localSlopes[index]
                let residual = best.residuals[index]
                guard residual <= tolerance, candidates[index].allSatisfy({
                    $0.label == match || $0.residual(at: slope) - residual > margin
                }) else { return nil }
            }
            guard corroborates(best, margin: margin, requiresProgression: requiresProgression) else { return nil }

            // A one-row shift may never be the nearest match at any of the seed
            // tilts. Fit each shift independently over the same rows it shares
            // with the winner, dropping only an unavailable name at a page edge.
            for offset in [-1, 1] {
                let shared = allAmounts.filter { labels.indices.contains(best.matches[$0] + offset) }
                let referenceMatches = shared.map { best.matches[$0] }
                guard let reference = score(referenceMatches, for: shared),
                      let shifted = score(referenceMatches.map { $0 + offset }, for: shared),
                      shifted.meanResidual - reference.meanResidual > margin else { return nil }
            }

            for amount in allAmounts {
                guard let label = bandLabels[amount], best.matches[amount] != label else { continue }
                let previousResidual = error(amount, label, slope: best.localSlopes[amount])
                guard previousResidual - best.residuals[amount] > margin else { return nil }
            }

            let signedAmounts = allAmounts.filter { isSignedPrice(priceTexts[$0]) }
            let discountLabels = signedAmounts.isEmpty ? [] : roles.indices.filter {
                if case .discount = roles[$0] { return true }
                return false
            }
            for amount in signedAmounts where discountLabels.contains(best.matches[amount]) {
                let label = best.matches[amount]
                // The preceding item must also have a resolved purchase.
                guard case .discount(let item) = roles[label], best.matches.contains(item) else { return nil }
                let slope = best.localSlopes[amount]
                func aligns(_ labelIndex: Int, with amountIndex: Int) -> Bool {
                    boxes[labels[labelIndex]].maxX <= boxes[amounts[amountIndex]].minX
                        && error(amountIndex, labelIndex, slope: slope) <= tolerance
                }
                // The fitted slope supplies the same alignment test used by the
                // legacy repair in raw coordinates.
                let amountRight = boxes[amounts[amount]].maxX
                guard !signedAmounts.contains(where: {
                          $0 != amount && abs(boxes[amounts[$0]].maxX - amountRight) <= priceColumnTolerance
                              && aligns(label, with: $0)
                      }),
                      !discountLabels.contains(where: { $0 != label && aligns($0, with: amount) }) else { return nil }
            }

            let amountByLabel = Dictionary(uniqueKeysWithValues: zip(best.matches.map { labels[$0] }, amounts))
            let movedParts = amountSet.union(amounts.compactMap { vatByAmount[$0] })
            let leftAndOther = bands.map { $0.filter { !movedParts.contains($0) } }
            // Keep any other already grouped fragments, but leave ambiguous bands
            // untouched if a price would be attached to multiple candidate names.
            guard leftAndOther.allSatisfy({ row in
                      row.filter { labelSet.contains($0) }.count <= 1 || row.allSatisfy { amountByLabel[$0] == nil }
                  }),
                  bands.allSatisfy({ row in
                      row.allSatisfy { movedParts.contains($0) || labelSet.contains($0) }
                          || row.allSatisfy { !movedParts.contains($0) }
                  }) else { return nil }
            let repaired = leftAndOther.filter { !$0.isEmpty }.map { row in
                row + row.flatMap { label -> [Int] in
                    guard let price = amountByLabel[label] else { return [] }
                    return vatByAmount[price].map { [price, $0] } ?? [price]
                }
            }
            // Include amounts outside the fit that already occupy the price
            // column, so moving a fitted amount cannot cross an existing price.
            let amountTail = Self.amountTail
            let priceColumn = Set(boxes.indices.filter { index in
                boxes[index].minX >= 0.45 && text[index].firstMatch(of: amountTail) != nil
                    && columnAmounts.contains { abs(boxes[$0].maxX - boxes[index].maxX) <= priceColumnTolerance }
            })
            func priceOrder(in rows: [[Int]]) -> [Int] {
                rows.flatMap { row in
                    row.filter { priceColumn.contains($0) }.sorted { boxes[$0].minX < boxes[$1].minX }
                }
            }
            guard priceOrder(in: bands) == priceOrder(in: repaired), !amountOwnershipNeedsReview(in: repaired)
            else { return nil }
            return repaired
        }

        if let repaired = repairedRows(from: constantAssignments, requiresProgression: false) {
            return (repaired, hasOrphan)
        }
        let assignments = piecewiseAssignments(candidates: candidates)
        if let repaired = repairedRows(from: constantAssignments.union(assignments), requiresProgression: true) {
            return (repaired, hasOrphan)
        }
        return (bands, true)
    }

    private enum LabelRole: Equatable {
        case item
        case discount(item: Int)
        case discountTotal
        case deposit
        case depositTotal
        case total
        case footer
        case other

        var takesDiscount: Bool {
            switch self {
            case .discount, .discountTotal: true
            case .item, .deposit, .depositTotal, .total, .footer, .other: false
            }
        }

        var endsPurchaseEdgeScan: Bool {
            switch self {
            case .item, .footer: true
            case .discount, .discountTotal, .deposit, .depositTotal, .total, .other: false
            }
        }

        var couldOwnUntaxedNonItemAmount: Bool {
            switch self {
            case .deposit, .depositTotal, .total: true
            case .item, .discount, .discountTotal, .footer, .other: false
            }
        }
    }

    private static func labelRoles(_ names: [String]) -> [LabelRole] {
        let discountTotal = #/^[S5]UMA\s+(?:[O0U]PU[S5]T|RABAT)/#.ignoresCase()
        let deposit = #/\b(?:DR[S5]|KAUCJA)\b/#.ignoresCase()
        let depositTotal = #/^[O0]PAK[O0]WAN[I1L]A\s+ZWR[O0]TNE\s+[S5]UMA$/#.ignoresCase()
        let returnHeading = #/^[O0]PAK[O0]WAN[I1L]A\s+ZWR[O0]TNE\b/#.ignoresCase()
        let footer = #/^(?:DZI[ĘE]KUJEMY|ZAPRASZAMY|DO\s+ZOBACZENIA)\b/#.ignoresCase()
        let total = #/^(?:[S5]UMA\s+P[L1IŁ]N|D[O0]\s+ZAP[L1IŁ]ATY)$/#.ignoresCase()
        let amountTail = Self.amountTail
        let discount = Self.discountName
        let locale = Locale(identifier: "en_US_POSIX")
        var item: Int?
        return names.enumerated().map { index, name in
            if let match = name.wholeMatch(of: discount),
               name.firstMatch(of: amountTail) == nil {
                // A run of discount rows can refer to the same purchase.
                guard let item,
                      match.1 == nil || match.1?.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: locale)
                        == names[item].folding(options: [.diacriticInsensitive, .caseInsensitive], locale: locale)
                else {
                    item = nil
                    return .other
                }
                return .discount(item: item)
            }
            item = nil
            if name.firstMatch(of: footer) != nil { return .footer }
            if (name.contains(".") || name.contains(",")), name.firstMatch(of: amountTail) != nil {
                return .other
            }
            if name.firstMatch(of: discountTotal) != nil { return .discountTotal }
            if name.wholeMatch(of: depositTotal) != nil { return .depositTotal }
            if name.firstMatch(of: deposit) != nil { return .deposit }
            if name.wholeMatch(of: total) != nil { return .total }
            if name.firstMatch(of: returnHeading) != nil || name.uppercased() == "PARAGON FISKALNY" { return .other }
            item = index
            return .item
        }
    }

    private static var bareAmount: Regex<(Substring, Substring)> {
        #/^\+?([0-9]{1,9}[.,][0-9]{2})(?:\s*P[L1IŁ]N)?$/#.ignoresCase()
    }

    private static var depositCalculation: Regex<(Substring, Substring)> {
        #/^[0-9]{1,6}(?:[.,][0-9]{1,4})?\s*[*×X=]\s*[0-9]{1,9}[.,][0-9]{2}\s+([0-9]{1,9}[.,][0-9]{2})(?:\s*P[L1IŁ]N)?$/#.ignoresCase()
    }

    private static func depositDecimal(_ text: Substring?) -> Decimal? {
        text.flatMap { Decimal(string: $0.replacingOccurrences(of: ",", with: "."),
                               locale: Locale(identifier: "en_US_POSIX")) }
    }

    /// A printed deposit subtotal pins a unique, ordered run of deposit
    /// amounts. Other bare amounts still compete on their observed geometry.
    private static func compatibleCandidates(
        _ candidates: [[PriceCandidate]], prices: [String], roles: [LabelRole]
    ) -> [[PriceCandidate]]? {
        let barePrice = Self.bareAmount
        let calculation = Self.depositCalculation
        let depositLabels = roles.indices.filter { roles[$0] == .deposit }
        let subtotalLabels = roles.indices.filter { roles[$0] == .depositTotal }
        let hasUntaxedRoles = !depositLabels.isEmpty || !subtotalLabels.isEmpty || roles.contains(.total)
        let bare = hasUntaxedRoles ? prices.map { $0.wholeMatch(of: barePrice)?.1 } : []
        var pinned: [Int: Int] = [:]
        let seesSubtotal = !subtotalLabels.isEmpty && candidates.indices.contains { index in
            bare[index] != nil && candidates[index].contains { roles[$0.label] == .depositTotal }
        }
        if seesSubtotal {
            guard subtotalLabels.count == 1, let subtotal = subtotalLabels.first,
                  let firstDeposit = depositLabels.first, firstDeposit < subtotal,
                  depositLabels.elementsEqual(firstDeposit..<subtotal) else { return nil }
            let values = prices.indices.map { index in
                depositDecimal(bare[index] ?? prices[index].wholeMatch(of: calculation)?.1)
            }
            var foundSubtotal: Int?
            for index in candidates.indices.dropFirst(depositLabels.count) {
                guard let subtotalValue = depositDecimal(bare[index]),
                      candidates[index].contains(where: { $0.label == subtotal }) else { continue }
                let depositPrices = (index - depositLabels.count)..<index
                let parts = depositPrices.compactMap { values[$0] }
                guard parts.count == depositLabels.count, parts.reduce(0, +) == subtotalValue,
                      zip(depositPrices, depositLabels).allSatisfy({ price, label in
                          candidates[price].contains { $0.label == label }
                      }) else { continue }
                guard foundSubtotal == nil else { return nil }
                foundSubtotal = index
            }
            guard let end = foundSubtotal else { return nil }
            pinned = Dictionary(uniqueKeysWithValues: zip((end - depositLabels.count)...end, depositLabels + [subtotal]))
        }

        let pinnedLabels = Set(pinned.values)
        return candidates.indices.map { index in
            let price = prices[index]
            let signed = isSignedPrice(price)
            if !signed, price.first == "-" || price.first == "−" { return [] }
            let untaxed = hasUntaxedRoles && bare[index] != nil
            let depositCalculation = !depositLabels.isEmpty && price.wholeMatch(of: calculation) != nil
            return candidates[index].filter { candidate in
                if let label = pinned[index] { return candidate.label == label }
                guard !pinnedLabels.contains(candidate.label) else { return false }
                let role = roles[candidate.label]
                if signed { return role.takesDiscount }
                switch role {
                case .item: return true
                case .total: return untaxed
                case .deposit: return untaxed || depositCalculation
                case .discount, .discountTotal, .depositTotal, .footer, .other: return false
                }
            }
        }
    }

    private static func alignRows(_ fragments: [TextFragment], verticalScale: CGFloat) -> [CGFloat] {
        // Use long text edges rather than short price boxes, whose corners
        // provide a noisy slope. Give the longer edges more weight.
        let samples = fragments.compactMap { fragment -> (y: CGFloat, slope: CGFloat, weight: CGFloat)? in
            guard fragment.box.width > 0.11, let slope = fragment.rowSlope,
                  abs(slope) < 0.25 * verticalScale else { return nil }
            return (fragment.box.midY, slope, fragment.box.width * fragment.box.width)
        }
        return fragments.map { fragment in
            let nearby = samples.filter { abs($0.y - fragment.box.midY) < slopeNeighborhood * verticalScale }
            let weight = nearby.reduce(0) { $0 + $1.weight }
            guard weight > 0 else { return fragment.box.midY }
            let slope = nearby.reduce(0) { $0 + $1.slope * $1.weight } / weight
            // A single tilted title should not shift otherwise level rows.
            let agreeingEdges = nearby.filter { abs($0.slope) >= 0.01 * verticalScale && $0.slope * slope > 0 }
            guard agreeingEdges.count >= 2 else { return fragment.box.midY }
            // Project centres to a common x. Estimate the slope locally because
            // the text can curve across a crumpled or curled receipt.
            let rise = slope * (fragment.box.midX - 0.5)
            return fragment.box.midY - rise
        }
    }
}

/// Compares what Vision actually read. It never reconstructs an amount from
/// arithmetic: the multiplication and printed total only help rank readings.
struct ReceiptOCRAssessment {
    private static let locale = Locale(identifier: "en_US_POSIX")

    private var fiscalTotal: Decimal?
    private var payableTotal: Decimal?
    private var itemTotal: Decimal = 0
    private var discountTotal: Decimal = 0
    private var balancedRows = 0
    private var namedBalancedRows = 0
    private var inconsistentRows = 0
    private var ambiguousDiscountRows = 0
    private var balancedAmounts: [Decimal: Int] = [:]
    private var discountAmounts: [Decimal: Int] = [:]
    private var unclassifiedAmounts: [Decimal: Int] = [:]

    init(lines: [String]) {
        let itemPattern = #/(?:^|[^0-9.,\p{L}])([0-9]{1,6}(?:[.,][0-9]{1,4})?)\s*(?:L|SZT|KG|G|M)?\s*[*×X=]\s*([0-9]{1,9}[.,][0-9]{2,4})\s+([0-9]{1,9}[.,][0-9]{2}0{0,2})(?![0-9.,])/#.ignoresCase()
        let discountPattern = #/^(?:OPUST|RABAT)\b.*?([+-]?[0-9]{1,9}[.,][0-9]{2})(?:\s+PLN)?(?:\s+[A-G])?$/#
        let discountItemPattern = #/
            ^(?:OPUST|RABAT)\b.*?[^0-9.,\p{L}]
            ([0-9]{1,6}(?:[.,][0-9]{1,4})?|I(?=\s*SZT\b))\s*(?:L|SZT|KG|G|M)?\s*[*×X=]\s*
            ([0-9]{1,9}[.,][0-9]{2,4})\s+([0-9]{1,9}[.,][0-9]{2}0{0,2})(?![0-9.,])
            (?:\s*PLN(?![\p{L}\p{N}]))?(?:\s*[A-G](?!\p{L}))?(.*)$
            /#
        let negativeAmount = #/
            (?:^|[^\p{L}\p{N}.,])[-−–—]\s*([0-9]{1,9}[.,][0-9]{2})(?![0-9.,])
            (?:\s*PLN(?![\p{L}\p{N}]))?(?:\s*[A-G](?![\p{L}\p{N}]))?(?=$|[^\p{L}\p{N}.,])
            /#.ignoresCase()
        let unsignedAmount = #/^\s*\+?([0-9]{1,9}[.,][0-9]{2})(?:\s*PLN)?(?:\s*[A-G])?\s*$/#
        let totalPattern = #/^(SUMA PLN|DO ZAPLATY)\s+([0-9]{1,9}[.,][0-9]{2})\s*(?:PLN)?$/#
        for (index, line) in lines.enumerated() {
            let label = line.uppercased().folding(options: .diacriticInsensitive, locale: Self.locale)
                .replacingOccurrences(of: "Ł", with: "L")
                .trimmingCharacters(in: .whitespaces)
            if let total = label.wholeMatch(of: totalPattern), let amount = Self.amount(total.2) {
                if total.1 == "DO ZAPLATY" { payableTotal = amount } else { fiscalTotal = amount }
            } else if let item = label.wholeMatch(of: discountItemPattern),
                      let quantity = item.1 == "I" ? 1 : Self.amount(item.1),
                      let unitPrice = Self.amount(item.2), let lineTotal = Self.amount(item.3),
                      quantity > 0, unitPrice > 0, lineTotal > 0 {
                ambiguousDiscountRows += 1
                // A joined discount label obscures the positive amount's role.
                if Self.matchesProduct(quantity, unitPrice, lineTotal) {
                    unclassifiedAmounts[lineTotal, default: 0] += 1
                }
                for discount in item.4.matches(of: negativeAmount).compactMap({ Self.amount($0.1) }) {
                    recordDiscount(discount)
                }
                if let unknown = item.4.wholeMatch(of: unsignedAmount), let amount = Self.amount(unknown.1) {
                    unclassifiedAmounts[amount, default: 0] += 1
                }
                // A lone signed amount may be a separate OCR fragment of this discount.
                let next = index + 1
                if lines.indices.contains(next),
                   let discount = lines[next].trimmingCharacters(in: .whitespaces).wholeMatch(of: negativeAmount),
                   let amount = Self.amount(discount.1) {
                    recordDiscount(amount)
                }
            } else if let discount = label.wholeMatch(of: discountPattern), let amount = Self.amount(discount.1) {
                recordDiscount(amount)
            } else if let item = line.firstMatch(of: itemPattern),
                      let quantity = Self.amount(item.1),
                      let unitPrice = Self.amount(item.2),
                      let lineTotal = Self.amount(item.3) {
                if Self.matchesProduct(quantity, unitPrice, lineTotal) {
                    balancedRows += 1
                    balancedAmounts[lineTotal, default: 0] += 1
                    itemTotal += lineTotal
                    if line[..<item.range.lowerBound].contains(where: \.isLetter) { namedBalancedRows += 1 }
                } else {
                    inconsistentRows += 1
                }
            }
        }
    }

    private var printedTotal: Decimal? { payableTotal ?? fiscalTotal }
    private var calculationRows: Int { balancedRows + inconsistentRows + ambiguousDiscountRows }

    private var reconciles: Bool {
        guard let printedTotal, balancedRows > 0, inconsistentRows == 0, ambiguousDiscountRows == 0 else { return false }
        return itemTotal - discountTotal == printedTotal
    }

    var needsRetry: Bool {
        printedTotal != nil && calculationRows > 0 && !reconciles
    }

    func improves(on original: Self) -> Bool {
        // Additional names alone cannot account for an ambiguous amount.
        guard original.ambiguousDiscountRows == 0 || reconciles,
              original.printedTotal != nil,
              printedTotal == original.printedTotal,
              original.payableTotal.map({ $0 == payableTotal }) ?? true,
              original.fiscalTotal.map({ $0 == fiscalTotal }) ?? true,
              inconsistentRows <= original.inconsistentRows,
              ambiguousDiscountRows == 0,
              calculationRows >= original.calculationRows,
              namedBalancedRows >= original.namedBalancedRows,
              original.balancedAmounts.allSatisfy({ balancedAmounts[$0.key, default: 0] >= $0.value }),
              original.discountAmounts.allSatisfy({ discountAmounts[$0.key, default: 0] >= $0.value }),
              original.unclassifiedAmounts.allSatisfy({ amount, count in
                  let classified = original.balancedAmounts[amount, default: 0] + original.discountAmounts[amount, default: 0]
                  return balancedAmounts[amount, default: 0] + discountAmounts[amount, default: 0] >= classified + count
              }) else { return false }
        return (reconciles && !original.reconciles) || namedBalancedRows > original.namedBalancedRows
            || (balancedRows > original.balancedRows && inconsistentRows < original.inconsistentRows)
    }

    private static func amount(_ value: Substring) -> Decimal? {
        Decimal(string: value.replacingOccurrences(of: ",", with: "."), locale: locale)
    }

    private mutating func recordDiscount(_ amount: Decimal) {
        let magnitude = abs(amount)
        discountAmounts[magnitude, default: 0] += 1
        discountTotal += magnitude
    }

    private static func matchesProduct(_ quantity: Decimal, _ unitPrice: Decimal, _ lineTotal: Decimal) -> Bool {
        // Fuel and other fractional quantities are rounded to cents.
        var product = quantity * unitPrice
        var rounded = Decimal()
        NSDecimalRound(&rounded, &product, 2, .plain)
        return rounded == lineTotal
    }
}

/// On-device OCR. Abstracted so the capture flow can be tested without Vision.
protocol ReceiptTextRecognizing: Sendable {
    func recognize(_ image: CGImage) async throws -> [TextFragment]
}

/// Vision-backed OCR: accurate level, Polish first, then English. Nothing leaves
/// the device here; the image is dropped by the caller as soon as this returns.
struct VisionReceiptRecognizer: ReceiptTextRecognizing {
    static let preferredLanguages = ["pl-PL", "en-US"]
    private static let renderContext = CIContext(options: [.cacheIntermediates: false])

    private enum ReadingError: Error { case imagePreparationFailed }

    func recognize(_ image: CGImage) async throws -> [TextFragment] {
        try await recognize(image, using: nil)
    }

    func recognize(
        _ image: CGImage, using read: (@Sendable (CGImage) async throws -> [TextFragment])?
    ) async throws -> [TextFragment] {
        let strips = ReceiptOCRStrip.plan(width: image.width, height: image.height)
        let aspectRatio = CGFloat(image.height) / CGFloat(image.width)
        let primary = try await Self.readPass(image, strips: strips, using: read, resampling: false)
        // Assess the complete receipt in each pass: its item rows and printed
        // total can be on different strips. Only the retry resamples each crop.
        let assessment = ReceiptOCRAssessment(lines: ReceiptLineOrdering.lines(from: primary, imageAspectRatio: aspectRatio))
        try Task.checkCancellation()
        guard assessment.needsRetry else { return primary }

        do {
            let alternate = try await Self.readPass(image, strips: strips, using: read, resampling: true)
            let alternateAssessment = ReceiptOCRAssessment(
                lines: ReceiptLineOrdering.lines(from: alternate, imageAspectRatio: aspectRatio)
            )
            try Task.checkCancellation()
            return alternateAssessment.improves(on: assessment) ? alternate : primary
        } catch let error as CancellationError {
            throw error
        } catch {
            try Task.checkCancellation()
            return primary
        }
    }

    private static func readPass(
        _ image: CGImage, strips: [ReceiptOCRStrip],
        using read: (@Sendable (CGImage) async throws -> [TextFragment])?, resampling: Bool
    ) async throws -> [TextFragment] {
        try Task.checkCancellation()
        if strips.isEmpty {
            let input = try prepare(image, resampling: resampling)
            try Task.checkCancellation()
            let fragments = try await (read ?? Self.read)(input)
            try Task.checkCancellation()
            return fragments
        }
        var mapped: [[TextFragment]] = []
        for strip in strips {
            try Task.checkCancellation()
            let fragments: [TextFragment]
            if let read {
                let input = try autoreleasepool { try prepareStrip(strip, in: image, resampling: resampling) }
                try Task.checkCancellation()
                fragments = try await read(input)
            } else {
                // An autorelease pool is thread-local and cannot span an await.
                // Run the synchronous Vision request with crop and resampling
                // in the same pool so only the text/geometry escapes this strip.
                fragments = try autoreleasepool {
                    let input = try prepareStrip(strip, in: image, resampling: resampling)
                    try Task.checkCancellation()
                    return try readStrip(input)
                }
            }
            try Task.checkCancellation()
            mapped.append(fragments.map { strip.map($0, toImageHeight: image.height) })
        }
        return ReceiptOCRStrip.merge(mapped, strips: strips, imageHeight: image.height)
    }

    private static func prepareStrip(_ strip: ReceiptOCRStrip, in image: CGImage, resampling: Bool) throws -> CGImage {
        let rect = CGRect(x: 0, y: strip.rows.lowerBound, width: image.width, height: strip.rows.count)
        guard let crop = image.cropping(to: rect) else { throw ReadingError.imagePreparationFailed }
        return try prepare(crop, resampling: resampling)
    }

    private static func prepare(_ image: CGImage, resampling: Bool) throws -> CGImage {
        guard resampling else { return image }
        guard let resized = resampled(image) else { throw ReadingError.imagePreparationFailed }
        return resized
    }

    private static func resampled(_ image: CGImage) -> CGImage? {
        // Different sampling can recover a digit or fragment from the same
        // photograph. Preserve the input bounds and cap large inputs.
        let longEdge = max(image.width, image.height)
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = CIImage(cgImage: image)
        switch longEdge {
        case ..<850: filter.scale = 1.5
        case ..<2_000: filter.scale = 1.35
        default: filter.scale = Float(1_600) / Float(longEdge)
        }
        guard let output = filter.outputImage else { return nil }
        return renderContext.createCGImage(output, from: output.extent)
    }

    private static func read(_ image: CGImage) async throws -> [TextFragment] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages(supported: request.supportedRecognitionLanguages)
            .map { Locale.Language(identifier: $0) }

        let observations = try await request.perform(on: image)
        return observations.compactMap { observation in
            guard let best = observation.topCandidates(1).first else { return nil }
            let width = observation.topRight.x - observation.topLeft.x
            let slope = width > 0.10 ? (observation.topRight.y - observation.topLeft.y) / width : nil
            return TextFragment(text: best.string, box: observation.boundingBox.cgRect, rowSlope: slope)
        }
    }

    private static func readStrip(_ image: CGImage) throws -> [TextFragment] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.minimumTextHeight = RecognizeTextRequest().minimumTextHeightFraction
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        request.recognitionLanguages = languages(supported: supported.map { Locale.Language(identifier: $0) })
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let best = observation.topCandidates(1).first else { return nil }
            let width = observation.topRight.x - observation.topLeft.x
            let slope = width > 0.10 ? (observation.topRight.y - observation.topLeft.y) / width : nil
            return TextFragment(text: best.string, box: observation.boundingBox, rowSlope: slope)
        }
    }

    private static func languages(supported: [Locale.Language]) -> [String] {
        let identifiers = Set(supported.map(\.maximalIdentifier))
        let usable = preferredLanguages.filter { identifiers.contains(Locale.Language(identifier: $0).maximalIdentifier) }
        return usable.isEmpty ? preferredLanguages : usable
    }

    /// Whether this device's Vision can read Polish (diacritics `ą ę ł ż …`).
    /// Shown as a hint on the edit screen when false.
    static var supportsPolish: Bool {
        let request = RecognizeTextRequest()
        let polish = Locale.Language(identifier: "pl-PL").maximalIdentifier
        return request.supportedRecognitionLanguages.contains { $0.maximalIdentifier == polish }
    }
}
