import Foundation

/// The colour dot shown beside a budget category name, mirroring Vesta Android's category rows.
///
/// Hestia reports a category hue in degrees (`color_hue`, 0–359). A monthly row takes the hue of its
/// catalog category when the catalog has one, and otherwise the hue the monthly row itself carries;
/// a missing or out-of-range hue shows no dot. The dot is decorative: the category text carries the meaning.
enum BudgetCategoryHue {
    /// Saturation and brightness of every category dot, as on Android (`Color.hsv(hue, 0.65, 0.85)`).
    static let saturation = 0.65
    static let brightness = 0.85

    /// `hue` when it is a valid degree value (0–359), otherwise `nil`.
    static func valid(_ hue: Int?) -> Int? {
        guard let hue, (0...359).contains(hue) else { return nil }
        return hue
    }

    /// The hue for a monthly category row: the catalog's hue for its category, else the row's own hue.
    static func hue(for category: BudgetCategory, catalog: [BudgetCategoryDefinition]) -> Int? {
        let catalogHue = category.categoryID.flatMap { id in catalog.first { $0.id == id } }?.colorHue
        return valid(catalogHue) ?? valid(category.colorHue)
    }

    /// The hue as a fraction of a full turn (0..<1), for `Color(hue:saturation:brightness:)`.
    static func fraction(_ hue: Int) -> Double {
        Double(hue) / 360
    }
}
