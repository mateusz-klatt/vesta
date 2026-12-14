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

    /// A device's last report. Nil means it has not reported since it was enrolled.
    static func deviceState(_ state: PresenceState?) -> LocalizedStringResource {
        guard let state else { return "Not reported yet" }
        return presence(state)
    }

    /// Product names are not translated. Nil when hestia does not know the platform.
    static func platform(_ platform: AlarmDevicePlatform?) -> String? {
        switch platform {
        case .ios: "iOS"
        case .android: "Android"
        case .unknown, nil: nil
        }
    }

    /// Whose device it is, with the platform when hestia knows it.
    static func deviceOwner(_ device: AlarmDeviceWire) -> String {
        [device.username, platform(device.platform)].compactMap { $0 }.joined(separator: " · ")
    }

    /// Names the device that would be removed, then says what that does.
    static func removalMessage(_ device: AlarmDeviceWire, locale: Locale) -> String {
        var consequence: LocalizedStringResource =
            "In automatic mode, the alarm may arm right away. To report presence again, reporting must be turned on again on the device."
        consequence.locale = locale
        return "\(device.deviceName)\n\n\(String(localized: consequence))"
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
