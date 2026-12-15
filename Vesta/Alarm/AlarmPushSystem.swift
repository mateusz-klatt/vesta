import Foundation
import UIKit
import UserNotifications

/// `UNUserNotificationCenter` alert permission. Requested only from the **Alarm notifications** toggle.
@MainActor
final class SystemNotificationPermission: NotificationPermissionRequesting {
    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }
}

/// APNs registration through `UIApplication`. Tokens arrive at the app delegate, which posts them to
/// ``AlarmPushInbox``.
@MainActor
final class SystemRemoteNotifications: RemoteNotificationRegistering {
    func registerForRemoteNotifications() { UIApplication.shared.registerForRemoteNotifications() }
    func unregisterForRemoteNotifications() { UIApplication.shared.unregisterForRemoteNotifications() }
}

/// The toggle intent and the accepted-registration fingerprint live in UserDefaults. Neither is a secret:
/// the APNs token is never stored, and the install id is a random UUID that only names this installation.
@MainActor
final class DefaultsAlarmPushStore: AlarmPushPreferenceStoring {
    private enum Key {
        static let enabled = "vesta.alarmPush.enabled"
        static let account = "vesta.alarmPush.account"
        static let fingerprint = "vesta.alarmPush.registered"
        static let installID = "vesta.alarmPush.installID"
        static let registration = "vesta.alarmPush.binding"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    var account: String? {
        get { defaults.string(forKey: Key.account) }
        set { defaults.set(newValue, forKey: Key.account) }
    }

    var registeredFingerprint: String? {
        get { defaults.string(forKey: Key.fingerprint) }
        set { defaults.set(newValue, forKey: Key.fingerprint) }
    }

    var registration: AlarmPushBinding? {
        get {
            guard let data = defaults.data(forKey: Key.registration) else { return nil }
            return try? JSONDecoder().decode(AlarmPushBinding.self, from: data)
        }
        set {
            let data = newValue.flatMap { try? JSONEncoder().encode($0) }
            defaults.set(data, forKey: Key.registration)
        }
    }

    var installID: String {
        if let stored = defaults.string(forKey: Key.installID), UUID(uuidString: stored) != nil { return stored }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: Key.installID)
        return created
    }
}

/// In-memory preferences for tests and an injected API.
@MainActor
final class MemoryAlarmPushStore: AlarmPushPreferenceStoring {
    var isEnabled = false
    var account: String?
    var registeredFingerprint: String?
    var registration: AlarmPushBinding?
    let installID: String

    init(installID: String = UUID().uuidString.lowercased()) { self.installID = installID }
}

/// Never prompts and never registers: the seam an injected API (tests) gets by default.
@MainActor
final class InertNotificationSeam: NotificationPermissionRequesting, RemoteNotificationRegistering {
    func requestAuthorization() async -> Bool { false }
    func registerForRemoteNotifications() {}
    func unregisterForRemoteNotifications() {}
}

/// Hands app-delegate and notification-center callbacks to the app state. Events that arrive before the
/// state attaches (a cold launch from a notification tap) are kept and delivered on attach.
@MainActor
final class AlarmPushInbox {
    enum Event: Equatable, Sendable {
        case registered(Data)
        case registrationFailed
        /// The user tapped an alarm notification.
        case opened(registrationID: String?)
        /// An alarm notification arrived while Vesta was in the foreground.
        case received(registrationID: String?)
    }

    static let shared = AlarmPushInbox()

    private var pending: [Event] = []
    private var sink: (@MainActor (Event) -> Bool)?

    func attach(_ sink: @escaping @MainActor (Event) -> Bool) {
        self.sink = sink
        let queued = pending
        pending = []
        for event in queued { _ = sink(event) }
    }

    @discardableResult
    func post(_ event: Event) -> Bool {
        if let sink { return sink(event) }
        if case .received = event { return false }
        pending.append(event)
        return false
    }
}
