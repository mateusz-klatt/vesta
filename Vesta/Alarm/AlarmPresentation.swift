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

    /// Why Auto can't arm the alarm.
    static func idle(_ reason: AlarmIdleReason) -> LocalizedStringResource {
        switch reason {
        case .noDevice: "Automatic mode can’t arm the alarm: there is no active presence device."
        case .silentDevices:
            "Automatic mode can’t arm the alarm: the presence devices have been silent for too long."
        case .locationUnknown: "Automatic mode can’t arm the alarm: it isn’t known whether everyone is away."
        case .memberNotCounted:
            "Automatic mode can’t arm the alarm: someone who used to be counted no longer is."
        case .unknown: "Automatic mode can’t arm the alarm right now."
        }
    }

    /// What it means that Auto doesn't count a member. With nobody counted the reasons don't matter.
    static func uncounted(_ status: AlarmUncountedStatus, nobodyCounted: Bool) -> LocalizedStringResource {
        switch nobodyCounted ? .unknown : status {
        case .missing:
            "Their phone no longer reports whether they’re home. Automatic mode won’t arm the alarm until it does or a manager leaves them out."
        case .held:
            "Their phone stopped reporting while the alarm was armed. Automatic mode can still arm the alarm without them until a counted person comes home or the mode is changed."
        case .leftOut: "Left out by a manager. Automatic mode can arm the alarm even while they’re home."
        case .neverCounted:
            "They’ve never had a phone that counts. Automatic mode can arm the alarm even while they’re home."
        case .unknown: "Automatic mode doesn’t check whether they’re home."
        }
    }

    static func leaveOutTitle(_ choice: AlarmLeaveOut) -> LocalizedStringResource {
        choice.leftOut ? "Leave \(choice.username) out?" : "Stop leaving \(choice.username) out?"
    }

    /// Either choice can change at once whether the alarm is armed.
    static func leaveOutMessage(_ choice: AlarmLeaveOut) -> LocalizedStringResource {
        choice.leftOut
            ? "Automatic mode will arm the alarm without checking whether they’re home, possibly right away. If they’re home then, they can set it off."
            : "If the alarm is armed, this can turn it off, and automatic mode may not arm it again until their phone is counted."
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
