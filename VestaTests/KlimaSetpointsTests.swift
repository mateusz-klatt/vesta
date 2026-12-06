import XCTest
@testable import Vesta

/// Issue #59: the A/C card offers only learned setpoints, as Vesta Android's `HestiaAirConditioningCard` does.
final class KlimaSetpointsTests: XCTestCase {
    func testControlFollowsTheNumberOfLearnedSetpoints() {
        XCTAssertEqual(KlimaSetpointControl(temps: []), .none)
        XCTAssertEqual(KlimaSetpointControl(temps: [22]), .fixed(22))
        // Duplicates are one learned setpoint, so they never reach a two-option control or a slider.
        XCTAssertEqual(KlimaSetpointControl(temps: [22, 22]), .fixed(22))
        XCTAssertEqual(KlimaSetpointControl(temps: [24, 22]), .choice([22, 24]))
        XCTAssertEqual(KlimaSetpointControl(temps: [24, 18, 22, 18]), .stepped([18, 22, 24]))
    }

    func testTargetSnapsToALearnedSetpoint() {
        // [22, 24] must not offer 23, which is not a learned IR program.
        XCTAssertEqual(KlimaSetpoints.target(temps: [22, 24], current: 23), 22)
        XCTAssertEqual(KlimaSetpoints.target(temps: [22, 24], current: 24), 24)
        XCTAssertEqual(KlimaSetpoints.target(temps: [24, 18, 22], current: 22), 22)
        XCTAssertEqual(KlimaSetpoints.target(temps: [24, 18, 22], current: 30), 18)
        XCTAssertEqual(KlimaSetpoints.target(temps: [22], current: 20), 22)
        XCTAssertEqual(KlimaSetpoints.target(temps: [22, 22], current: 0), 22)
        XCTAssertNil(KlimaSetpoints.target(temps: [], current: 22))
    }

    func testSetSendsTheSnappedTargetNeverAnUnlearnedReportedTemperature() {
        let programs = ["cool": [22, 24], "heat": [18, 20, 26]]
        // Hestia reports 23 °C (klima_state.temp), which is not a learned program: Set sends 22.
        XCTAssertEqual(KlimaSetpoints.setTarget(programs: programs, mode: "cool", current: 23), 22)
        XCTAssertEqual(KlimaSetpoints.setTarget(programs: programs, mode: "cool", current: 24), 24)
        // A reported temperature learned for another mode is not carried into this one.
        XCTAssertEqual(KlimaSetpoints.setTarget(programs: programs, mode: "heat", current: 24), 18)
        XCTAssertEqual(KlimaSetpoints.setTarget(programs: programs, mode: "heat", current: 26), 26)
        XCTAssertNil(KlimaSetpoints.setTarget(programs: programs, mode: "dry", current: 22))
        XCTAssertNil(KlimaSetpoints.setTarget(programs: [:], mode: "", current: 0))
        for mode in programs.keys {
            for current in 0...40 {
                let sent = KlimaSetpoints.setTarget(programs: programs, mode: mode, current: current)
                XCTAssertTrue(programs[mode]!.contains(sent!), "\(mode) \(current)")
            }
        }
    }

    func testSliderPositionsAreIndexesOfLearnedSetpoints() {
        let setpoints = [18, 22, 24, 30]
        XCTAssertEqual(KlimaSetpoints.index(of: 24, in: setpoints), 2)
        XCTAssertEqual(KlimaSetpoints.index(of: 23, in: setpoints), 0)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 0, in: setpoints), 18)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 1.4, in: setpoints), 22)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 1.6, in: setpoints), 24)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 3, in: setpoints), 30)
        // Halfway between two stops rounds away from zero, to the warmer setpoint.
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 0.5, in: setpoints), 22)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 1.5, in: setpoints), 24)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 2.5, in: setpoints), 30)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: -0.5, in: setpoints), 18)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: -2, in: setpoints), 18)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: 9, in: setpoints), 30)
        XCTAssertEqual(KlimaSetpoints.setpoint(atPosition: .nan, in: setpoints), 18)
        XCTAssertNil(KlimaSetpoints.setpoint(atPosition: 0, in: []))
        // Every slider position lands on a learned setpoint, never on a value between two of them.
        for step in 0...30 {
            let setpoint = KlimaSetpoints.setpoint(atPosition: Double(step) / 10, in: setpoints)
            XCTAssertTrue(setpoints.contains(try XCTUnwrap(setpoint)))
        }
    }

    func testTintRunsFromColdestToWarmestByIndex() {
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: 0, count: 3), 0)
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: 1, count: 3), 0.5)
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: 2, count: 3), 1)
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: 5, count: 3), 1)
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: -1, count: 3), 0)
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: 0, count: 1), 0)
        XCTAssertEqual(KlimaSetpoints.tintFraction(index: 0, count: 0), 0)
    }
}
