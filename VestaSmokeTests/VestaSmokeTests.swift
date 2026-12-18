import XCTest

/// Opens every screen of a Release build and checks that the app survives. Run by `scripts/smoke/run.sh` with synthetic
/// answers. It exists because #114 crashed only on iOS 27, which neither CI nor `make uat` runs.
@MainActor
final class VestaSmokeTests: XCTestCase {
    private let app = XCUIApplication()

    func testEveryScreenOpensAndTheAppSurvives() throws {
        continueAfterFailure = false
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SMOKE_URL"], "Run scripts/smoke/run.sh")
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-vesta.language", "en"]
        app.launch()
        signIn(url)

        // #114 came up while the receipt list replaced its spinner, soon after a launch.
        for launch in 1...4 {
            app.terminate()
            app.launch()
            open("Review receipts")
            let row = app.buttons["receipts.row"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20), "No receipts after launch \(launch)")
            if launch == 2 {
                row.tap()
                XCTAssertTrue(app.descendants(matching: .any)["receipts.detail"].firstMatch.waitForExistence(timeout: 10))
                goBack()
            }
            if launch == 3 {
                app.buttons["Receipt groups"].firstMatch.tap()
                XCTAssertTrue(app.navigationBars["Receipt groups"].waitForExistence(timeout: 10))
                goBack()
            }
            finish("Review receipts, launch \(launch)")
        }

        for _ in 1...2 {
            XCUIDevice.shared.press(.home)
            app.activate()
            open("Review receipts")
            finish("Review receipts after the background")
        }
        for screen in ["Budget", "Alarm", "Calendar", "Add receipt", "Settings"] {
            open(screen)
            if screen == "Alarm" {
                XCTAssertTrue(app.descendants(matching: .any)["alarm.armed"].firstMatch.waitForExistence(timeout: 20))
            }
            finish(screen)
        }
    }

    private func signIn(_ url: String) {
        type(url, into: app.textFields["connect.serverURL"])
        app.buttons["connect.saveServer"].firstMatch.tap()
        type("example", into: app.textFields["connect.username"])
        type("example\n", into: app.secureTextFields["connect.password"])
        dismissPasswordOffer()
        if !home("Settings").waitForExistence(timeout: 10), app.buttons["connect.signIn"].firstMatch.isHittable {
            app.buttons["connect.signIn"].firstMatch.tap()
        }
        XCTAssertTrue(home("Settings").waitForExistence(timeout: 30), "Sign-in did not reach Home")
        checkAlive("Home")
    }

    private func type(_ text: String, into field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 30), "A sign-in field is missing")
        field.tap()
        field.typeText(text)
    }

    private func home(_ button: String) -> XCUIElement { app.navigationBars.buttons[button].firstMatch }

    private func open(_ screen: String) {
        dismissPasswordOffer()
        XCTAssertTrue(home(screen).waitForExistence(timeout: 20), "No \(screen) button on Home")
        home(screen).tap()
    }

    /// Takes a picture, closes the sheet and checks that Home answers again.
    private func finish(_ name: String) {
        let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["Done", "Cancel"])).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15), "\(name) did not open")
        checkAlive(name)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "\(name) did not close")
        checkAlive("\(name), closed")
    }

    private func goBack() {
        // Home's bar is under the sheet and comes first, so ask for the button by name.
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(app.buttons["receipts.row"].firstMatch.waitForExistence(timeout: 10), "Back did not return to the list")
    }

    private func dismissPasswordOffer() {
        let notNow = app.buttons["Not Now"].firstMatch
        if notNow.waitForExistence(timeout: 1) { notNow.tap() }
    }

    private func checkAlive(_ name: String) {
        XCTAssertEqual(app.state, .runningForeground, "The app is gone: \(name)")
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
        print("SMOKE \(name)")
    }
}
