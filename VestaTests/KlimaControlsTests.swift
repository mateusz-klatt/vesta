import XCTest
@testable import Vesta

final class KlimaControlsTests: XCTestCase {
    private func klima(
        file: String? = "k.ir",
        programs: [String: [Int]]? = ["cool": [18, 20, 22], "heat": [24]],
        presets: [String]? = ["off"]
    ) -> Components.Schemas.Klima {
        .init(file: file, powerOn: programs.map { .init(additionalProperties: $0) }, presets: presets)
    }

    func testTurnOffNeedsTheAdvertisedOffPreset() {
        XCTAssertTrue(KlimaControls(klima()).canTurnOff)
        XCTAssertEqual(KlimaControls(klima()).offButton, "off")
        XCTAssertTrue(KlimaControls(klima(presets: ["swing", "off"])).canTurnOff)

        for presets in [nil, [], ["swing"], ["OFF"], ["off_cool_22"]] as [[String]?] {
            let controls = KlimaControls(klima(presets: presets))
            XCTAssertFalse(controls.canTurnOff, "presets: \(String(describing: presets))")
            XCTAssertNil(controls.offButton, "presets: \(String(describing: presets))")
        }
    }

    func testNothingIsSendableWithoutTheIRFile() {
        for file in [nil, "", " ", "\t\n"] as [String?] {
            let controls = KlimaControls(klima(file: file))
            XCTAssertNil(controls.file, "file: \(String(describing: file))")
            XCTAssertFalse(controls.isAvailable)
            XCTAssertFalse(controls.canTurnOff)
            XCTAssertNil(controls.setButton(mode: "cool", temp: 20))
            XCTAssertFalse(controls.allows(file: file ?? "", button: "off"))
        }
        let none = KlimaControls(nil)
        XCTAssertFalse(none.canTurnOff)
        XCTAssertTrue(none.programs.isEmpty)
        XCTAssertNil(none.setButton(mode: "cool", temp: 20))
    }

    func testSetSendsOnlyAdvertisedProgramSetpoints() {
        let controls = KlimaControls(klima())
        XCTAssertEqual(controls.setButton(mode: "cool", temp: 20), "on_cool_20")
        XCTAssertEqual(controls.setButton(mode: "heat", temp: 24), "on_heat_24")
        XCTAssertNil(controls.setButton(mode: "cool", temp: 21))   // inside the slider span, never learned
        XCTAssertNil(controls.setButton(mode: "cool", temp: 24))   // learned for heat, not for cool
        XCTAssertNil(controls.setButton(mode: "dry", temp: 20))    // mode not advertised
        XCTAssertNil(KlimaControls(klima(programs: nil)).setButton(mode: "cool", temp: 20))
    }

    func testOffAvailabilityIsIndependentOfPrograms() {
        let controls = KlimaControls(klima(presets: ["swing"]))
        XCTAssertFalse(controls.canTurnOff)
        XCTAssertEqual(controls.setButton(mode: "cool", temp: 18), "on_cool_18")
    }

    func testAvailabilityNeedsAFileAndAProgram() {
        XCTAssertTrue(KlimaControls(klima()).isAvailable)
        XCTAssertTrue(KlimaControls(klima(presets: nil)).isAvailable)
        XCTAssertFalse(KlimaControls(klima(programs: nil)).isAvailable)
        XCTAssertFalse(KlimaControls(klima(programs: [:])).isAvailable)
        XCTAssertFalse(KlimaControls(nil).isAvailable)
    }

    func testAllowsOnlyCommandsTheCurrentAdvertisementStillCarries() {
        let controls = KlimaControls(klima())
        XCTAssertTrue(controls.allows(file: "k.ir", button: "off"))
        XCTAssertTrue(controls.allows(file: "k.ir", button: "on_cool_20"))
        XCTAssertTrue(controls.allows(file: "k.ir", button: "on_heat_24"))

        XCTAssertFalse(controls.allows(file: "other.ir", button: "off"))       // file changed
        XCTAssertFalse(controls.allows(file: "other.ir", button: "on_cool_20"))
        XCTAssertFalse(controls.allows(file: "k.ir", button: "on_cool_21"))    // never learned
        XCTAssertFalse(controls.allows(file: "k.ir", button: "on_dry_20"))     // mode withdrawn
        for button in ["swing", "on_", "on_cool", "on_cool_", "on_cool_x", "cool_20", ""] {
            XCTAssertFalse(controls.allows(file: "k.ir", button: button), button)
        }
        XCTAssertFalse(KlimaControls(klima(presets: ["swing"])).allows(file: "k.ir", button: "off"))
        XCTAssertFalse(KlimaControls(nil).allows(file: "k.ir", button: "on_cool_20"))
    }

    func testAllowsHandlesModesContainingUnderscores() {
        let controls = KlimaControls(klima(programs: ["fan_only": [20]]))
        XCTAssertEqual(controls.setButton(mode: "fan_only", temp: 20), "on_fan_only_20")
        XCTAssertTrue(controls.allows(file: "k.ir", button: "on_fan_only_20"))
        XCTAssertFalse(controls.allows(file: "k.ir", button: "on_fan_20"))
    }
}
