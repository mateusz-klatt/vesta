import Foundation

/// Localized labels for hestia's alarm values. No sensor names: an event shows only its kind.
enum AlarmPresentation {
    static func mode(_ mode: AlarmMode) -> LocalizedStringResource {
        switch mode {
        case .auto: "Automatic"
        case .armed: "Armed"
        case .disarmed: "Disarmed"
        case .unknown: "Unknown mode"
        }
    }

    static func household(_ household: AlarmHousehold) -> LocalizedStringResource {
        switch household {
        case .empty: "Everyone is away"
        case .occupied: "Someone is home"
        case .unknown: "Not everyone’s presence is known"
        }
    }

    static func presence(_ presence: PresenceState) -> LocalizedStringResource {
        switch presence {
        case .home: "At home"
        case .away: "Away"
        case .unknown: "Unknown"
        }
    }

    static func kind(_ kind: AlarmEventKind) -> LocalizedStringResource {
        switch kind {
        case .door: "Door opened"
        case .motion: "Motion detected"
        case .unknown: "Sensor triggered"
        }
    }

    static func state(_ state: AlarmEventState) -> LocalizedStringResource {
        switch state {
        case .pending: "Pending"
        case .fired: "Alarm raised"
        case .cancelled: "Cancelled"
        case .unknown: "Unknown"
        }
    }
}
