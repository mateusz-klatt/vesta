import XCTest
@testable import Vesta

/// Issue #59: monthly category rows show the category hue dot, as on Vesta Android.
final class BudgetCategoryHueTests: XCTestCase {
    private func category(id: String?, hue: Int?) -> BudgetCategory {
        BudgetCategory(
            categoryID: id, name: "Weekly food", expenses: 10, refunds: 0, netSpending: 10, limit: nil, colorHue: hue
        )
    }

    private func definition(id: String, hue: Int?) -> BudgetCategoryDefinition {
        BudgetCategoryDefinition(
            id: id, name: "Groceries", displayName: nil, parentID: nil, colorHue: hue, archived: false, translations: [:]
        )
    }

    func testOnlyDegreeHuesAreValid() {
        XCTAssertEqual(BudgetCategoryHue.valid(0), 0)
        XCTAssertEqual(BudgetCategoryHue.valid(359), 359)
        XCTAssertNil(BudgetCategoryHue.valid(360))
        XCTAssertNil(BudgetCategoryHue.valid(-1))
        XCTAssertNil(BudgetCategoryHue.valid(nil))
    }

    func testCatalogHueWinsThenTheRowsOwnHue() {
        let catalog = [definition(id: "groceries", hue: 120), definition(id: "fuel", hue: nil)]
        XCTAssertEqual(BudgetCategoryHue.hue(for: category(id: "groceries", hue: 30), catalog: catalog), 120)
        XCTAssertEqual(BudgetCategoryHue.hue(for: category(id: "fuel", hue: 30), catalog: catalog), 30)
        XCTAssertEqual(BudgetCategoryHue.hue(for: category(id: "unknown", hue: 30), catalog: catalog), 30)
        XCTAssertNil(BudgetCategoryHue.hue(for: category(id: "groceries", hue: nil), catalog: []))
        XCTAssertNil(BudgetCategoryHue.hue(for: category(id: nil, hue: nil), catalog: catalog))
        // An out-of-range catalog hue falls back to the row's hue instead of drawing a wrong colour.
        let invalid = [definition(id: "groceries", hue: 400)]
        XCTAssertEqual(BudgetCategoryHue.hue(for: category(id: "groceries", hue: 30), catalog: invalid), 30)
        XCTAssertNil(BudgetCategoryHue.hue(for: category(id: "groceries", hue: nil), catalog: invalid))
    }

    func testDotColourMatchesAndroid() {
        XCTAssertEqual(BudgetCategoryHue.fraction(0), 0)
        XCTAssertEqual(BudgetCategoryHue.fraction(180), 0.5)
        XCTAssertEqual(BudgetCategoryHue.saturation, 0.65)
        XCTAssertEqual(BudgetCategoryHue.brightness, 0.85)
    }

    func testMonthlyRowsDecodeTheirOwnHue() throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(BudgetMappingTests.monthlyJSON.utf8)) as? [String: Any]
        )
        var rows = try XCTUnwrap(object["category_spend"] as? [[String: Any]])
        rows[0]["color_hue"] = 210
        rows[1]["color_hue"] = 720
        object["category_spend"] = rows
        let wire = try JSONDecoder().decode(
            Components.Schemas.BudgetAnalyticsMonthlyBudget.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let monthly = try BudgetMonthly(wire: wire)

        XCTAssertEqual(monthly.categories[0].colorHue, 210)
        XCTAssertNil(monthly.categories[1].colorHue)
    }
}
