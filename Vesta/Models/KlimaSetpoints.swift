import Foundation

/// How the A/C card offers a mode's learned setpoints, mirroring Vesta Android's `HestiaAirConditioningCard`.
///
/// Only setpoints advertised in Hestia's `klima.power_on` for the mode are learned IR programs, so the card
/// never offers a value between them: one setpoint is a label only, two are a two-option segmented control
/// (a two-stop slider can't step reliably by touch and VoiceOver alike), and more are a slider over the
/// **indexes** of the learned setpoints, so it snaps to real programs.
enum KlimaSetpointControl: Equatable, Sendable {
    /// No learned setpoint: nothing can be sent.
    case none
    /// One learned setpoint, shown in the temperature label only.
    case fixed(Int)
    /// Two learned setpoints, offered as a segmented control.
    case choice([Int])
    /// More than two learned setpoints, offered as a slider that steps from one learned setpoint to the next.
    case stepped([Int])

    init(temps: [Int]) {
        let setpoints = KlimaSetpoints.learned(temps)
        switch setpoints.count {
        case 0: self = .none
        case 1: self = .fixed(setpoints[0])
        case 2: self = .choice(setpoints)
        default: self = .stepped(setpoints)
        }
    }
}

enum KlimaSetpoints {
    /// The distinct learned setpoints, coldest first.
    static func learned(_ temps: [Int]) -> [Int] {
        Array(Set(temps)).sorted()
    }

    /// The setpoint the card shows and sends: `current` when it is a learned setpoint, otherwise the coldest
    /// learned one; `nil` when the mode has no learned setpoint.
    static func target(temps: [Int], current: Int) -> Int? {
        let setpoints = learned(temps)
        return setpoints.contains(current) ? current : setpoints.first
    }

    /// The setpoint **Set** sends for `mode`: the learned setpoint the card shows (`current` snapped to the
    /// mode's learned setpoints), never Hestia's reported `klima_state` temperature unless the user's value
    /// is that learned setpoint; `nil` when the mode has no learned setpoint.
    static func setTarget(programs: [String: [Int]], mode: String, current: Int) -> Int? {
        target(temps: programs[mode] ?? [], current: current)
    }

    /// The slider position of `setpoint`, or the first position when it is not learned.
    static func index(of setpoint: Int, in setpoints: [Int]) -> Int {
        setpoints.firstIndex(of: setpoint) ?? 0
    }

    /// The learned setpoint at a slider position, rounded to the nearest index and kept in range.
    static func setpoint(atPosition position: Double, in setpoints: [Int]) -> Int? {
        guard !setpoints.isEmpty else { return nil }
        let rounded = position.isFinite ? position.rounded(.toNearestOrAwayFromZero) : 0
        let index = Int(min(max(0, rounded), Double(setpoints.count - 1)))
        return setpoints[index]
    }

    /// How warm the slider tint is, from 0 at the coldest learned setpoint to 1 at the warmest.
    static func tintFraction(index: Int, count: Int) -> Double {
        guard count > 1 else { return 0 }
        return min(max(0, Double(index) / Double(count - 1)), 1)
    }
}
