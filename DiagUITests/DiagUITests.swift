import XCTest

@MainActor
final class DiagUITests: XCTestCase {
    let app = XCUIApplication()
    private func note(_ s: String) { print("DIAGUI \(s) state=\(app.state.rawValue)") }
    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }
    private func type(_ f: XCUIElement, _ s: String) { XCTAssertTrue(f.waitForExistence(timeout: 30)); f.tap(); f.typeText(s) }
    private func label(_ names: String...) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN %@", names)).firstMatch
    }
    private func alive(_ s: String) { note(s); if app.state != .runningForeground { XCTFail("app gone after \(s)"); app.launch() } }

    func testTaps() throws {
        continueAfterFailure = true
        let env = ProcessInfo.processInfo.environment
        app.launchArguments = ["-AppleLanguages", "(pl)", "-AppleLocale", "pl_PL"]
        app.launch()
        let server = app.textFields["connect.serverURL"]
        if server.waitForExistence(timeout: 20) {
            type(server, env["DIAG_URL"]!); app.buttons["connect.saveServer"].tap()
            type(app.textFields["connect.username"], env["DIAG_USER"]!)
            type(app.secureTextFields.firstMatch, env["DIAG_PASS"]! + "\n")
        }
        let settings = label("Ustawienia")
        if !settings.waitForExistence(timeout: 15) {
            for b in app.buttons.allElementsBoundByIndex where b.isHittable && b.label.hasPrefix("Zaloguj") { b.tap() }
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 30)); sleep(3); shot("home"); alive("signed in")
        note("buttons \(app.navigationBars.buttons.allElementsBoundByIndex.map(\.label))")
        let pair = label("Sparuj iPhone’a", "Sparuj iPhone'a", "Sparuj iPhone", "Sparuj tego iPhone’a")
        if pair.exists {
            pair.tap(); sleep(2); shot("pair")
            let inSheet = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sparuj'")).allElementsBoundByIndex.last { $0.isHittable }
            inSheet?.tap(); sleep(6); shot("paired"); alive("pair")
        }
        note("buttons \(app.navigationBars.buttons.allElementsBoundByIndex.map(\.label))")
        let names: [String: [String]] = ["receipts": ["Przejrzyj paragony", "Sprawdź paragony"]]
        func receipts() -> XCUIElement { app.buttons.matching(NSPredicate(format: "label IN %@", names["receipts"]!)).firstMatch }
        func close() { let d = label("Gotowe", "Anuluj", "Zamknij"); if d.waitForExistence(timeout: 3) { d.tap() } else { app.swipeDown(velocity: .fast) }; sleep(1) }
        for round in 0..<6 {
            app.terminate(); app.launch()
            guard receipts().waitForExistence(timeout: 20) else { XCTFail("no receipts button"); shot("nobutton"); break }
            receipts().tap()
            let row = app.buttons["receipts.row"].firstMatch
            if round == 0 { sleep(3); shot("receipts") } else { _ = row.waitForExistence(timeout: 10) }
            alive("cold \(round) list row=\(row.exists)")
            if round % 3 == 1, row.exists { row.tap(); sleep(2); alive("cold \(round) detail"); shot("detail"); app.navigationBars.buttons.firstMatch.tap(); sleep(1); alive("cold \(round) back") }
            let groups = label("Grupy paragonów")
            if round % 3 == 2, groups.exists { groups.tap(); sleep(2); alive("cold \(round) groups"); app.navigationBars.buttons.firstMatch.tap(); sleep(1); alive("cold \(round) groups back") }
            close(); alive("cold \(round) closed")
        }
        for round in 0..<4 {
            receipts().tap(); if round % 2 == 1 { close() } else { sleep(1); close() }; alive("warm \(round)")
            XCUIDevice.shared.press(.home); sleep(1); app.activate(); if receipts().waitForExistence(timeout: 10) { receipts().tap() }; sleep(2); alive("foreground \(round)"); close()
        }
        for name in ["Budżet", "Kalendarz", "Alarm", "Dodaj paragon", "Ustawienia"] {
            let b = label(name); guard b.waitForExistence(timeout: 5) else { note("no \(name)"); continue }
            b.tap(); sleep(3); alive(name); shot(name)
            if name == "Alarm" { let d = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Urządzenia'")).firstMatch
                for _ in 0..<4 where !d.isHittable { app.swipeUp() }
                if d.exists { d.tap(); sleep(2); alive("devices"); shot("devices"); app.navigationBars.buttons.firstMatch.tap(); sleep(1); alive("devices back") } }
            close(); alive("\(name) closed")
        }
    }
}
