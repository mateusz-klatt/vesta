import SwiftUI
import UIKit
import UserNotifications

@main
struct VestaApp: App {
    @State private var app: AppState
    @UIApplicationDelegateAdaptor(VestaAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if VESTA_UAT
        // UAT build configuration only: refuse to start outside scripts/uat.sh (docs/UAT.md).
        UATSeam.enforceHandshake()
        #endif
        NavigationBarAssertionHandler.install()
        // Before AppState, which may ask for a refresh while it restores the presence opt-in.
        BackgroundPresenceRefreshScheduler.shared.register()
        let state = AppState()
        BackgroundPresenceRefreshScheduler.shared.onRefresh = { [presence = state.presence] in
            await presence.backgroundRefresh()
        }
        _app = State(initialValue: state)
        AlarmPushInbox.shared.attach { [weak state] event in state?.handleAlarmPush(event) ?? false }
    }

    var body: some Scene {
        WindowGroup {
            content
                .environment(app)
                // Button labels take this tint. Switches, sliders, filled buttons and icons set ``Theme/accent`` themselves.
                .tint(Theme.accentText)
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS drops the SSE socket while suspended; re-sync the moment we return
            // (reconnect + fresh snapshot) instead of waiting for the dead stream to
            // be noticed, and stop the subscription while backgrounded.
            switch phase {
            case .active: app.enterForeground()
            case .background: app.enterBackground()
            default: break
            }
        }
    }

    /// `.id(language)` re-mounts the view tree on a language change so UIKit-bridged
    /// strings (e.g. the navigation title) re-resolve too. AppState lives on the App
    /// struct, so session/token/cache survive the re-mount and bootstrap is a no-op.
    private var content: some View {
        RootView()
            .appLanguage(app.appLanguage)
            .id(app.appLanguage ?? "system")
    }
}

extension View {
    /// Apply the in-app language override (locale + RTL layout). nil = follow the
    /// system. Reused on the root and on presented sheets so they mirror too.
    @ViewBuilder func appLanguage(_ language: String?) -> some View {
        if let language {
            self
                .environment(\.locale, Locale(identifier: language))
                .environment(\.layoutDirection, Lang.isRTL(language) ? .rightToLeft : .leftToRight)
        } else {
            self
        }
    }
}

/// APNs tokens and alarm notification taps. All decisions live in ``AlarmPushRegistrar`` and ``AppState``;
/// this only relays the system callbacks through ``AlarmPushInbox``.
final class VestaAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AlarmPushInbox.shared.post(.registered(deviceToken))
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        AlarmPushInbox.shared.post(.registrationFailed)
    }

    // hestia's alert is generic; every Vesta notification is an alarm, so a tap opens the alarm screen.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = alarmRegistrationID(in: response.notification)
        Task { @MainActor in AlarmPushInbox.shared.post(.opened(registrationID: id)) }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        let id = alarmRegistrationID(in: notification)
        let present = await AlarmPushInbox.shared.post(.received(registrationID: id))
        return present ? [.banner, .list, .sound] : []
    }

    private nonisolated func alarmRegistrationID(in notification: UNNotification) -> String? {
        guard let value = notification.request.content.userInfo["registration_id"] else { return nil }
        return value as? String ?? ""
    }
}
