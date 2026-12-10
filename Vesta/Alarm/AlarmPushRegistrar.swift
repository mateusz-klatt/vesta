import CryptoKit
import Foundation
import Observation

/// Asks iOS whether Vesta may show alerts. Only called when the user turns alarm notifications on.
@MainActor
protocol NotificationPermissionRequesting: AnyObject {
    /// True when alerts are allowed (iOS prompts only the first time).
    func requestAuthorization() async -> Bool
}

/// The APNs registration calls on `UIApplication`.
@MainActor
protocol RemoteNotificationRegistering: AnyObject {
    func registerForRemoteNotifications()
    func unregisterForRemoteNotifications()
}

/// What this iPhone remembers about alarm push. The APNs token itself is never stored: only a
/// fingerprint of the registration hestia accepted, so a changed token is sent again.
@MainActor
protocol AlarmPushPreferenceStoring: AnyObject {
    var isEnabled: Bool { get set }
    /// A one-way key of the (origin, actor) the intent belongs to.
    var account: String? { get set }
    /// The fingerprint of the registration hestia last accepted.
    var registeredFingerprint: String? { get set }
    /// A random per-installation id, created on first use.
    var installID: String { get }
}

/// Registers this iPhone for hestia's alarm push (#441) once the user opts in.
///
/// Turning the toggle on asks iOS for alert permission and, only if granted, registers with APNs; the
/// token is posted to hestia and posted again whenever iOS hands over a different one. Turning it off,
/// unpairing, and logging out delete the registration on hestia first, then unregister from APNs.
/// Toggling is single-flight, and each stop bumps the generation so a late response changes nothing.
@MainActor
@Observable
final class AlarmPushRegistrar {
    enum Notice: Equatable {
        case permissionDenied, failed, unavailable
    }

    private(set) var isEnabled: Bool
    /// A toggle change is in flight; the switch is disabled so a double tap acts once.
    private(set) var isBusy = false
    private(set) var notice: Notice?

    @ObservationIgnored private let api: (any AlarmPushAPI)?
    @ObservationIgnored private let permission: any NotificationPermissionRequesting
    @ObservationIgnored private let registering: any RemoteNotificationRegistering
    @ObservationIgnored private let store: any AlarmPushPreferenceStoring
    @ObservationIgnored private let environment: AlarmPushRegistration.Environment
    /// The manager session a registration may use now, or nil when none may be sent.
    @ObservationIgnored var target: @MainActor () -> AlarmSessionTarget? = { nil }
    /// False once this session's capabilities are known to lack `alarm.view`.
    @ObservationIgnored var isAllowed: @MainActor () -> Bool = { false }

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var desiredToken: String?
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    /// The newest POST or DELETE. Each waits for the one before, so hestia sees this install's writes in order.
    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// A POST was sent in this generation, so hestia may hold a registration even if it was not confirmed.
    @ObservationIgnored private var mayBeRegistered = false

    init(api: (any AlarmPushAPI)?,
         permission: any NotificationPermissionRequesting,
         registering: any RemoteNotificationRegistering,
         store: any AlarmPushPreferenceStoring,
         environment: AlarmPushRegistration.Environment = AlarmPushRegistrar.buildEnvironment,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
        self.api = api
        self.permission = permission
        self.registering = registering
        self.store = store
        self.environment = environment
        isEnabled = store.isEnabled
        mayBeRegistered = store.registeredFingerprint != nil
    }

    /// Debug and UAT builds sign with the development `aps-environment`; Release (TestFlight, App Store) with production.
    nonisolated static var buildEnvironment: AlarmPushRegistration.Environment {
        #if DEBUG
        .sandbox
        #else
        .production
        #endif
    }

    // MARK: - Settings

    /// The **Alarm notifications** toggle.
    func setEnabled(_ enabled: Bool) async {
        guard !isBusy, enabled != isEnabled else { return }
        if enabled {
            await enable()
        } else {
            isBusy = true
            await stop(target: target())?.value
            isBusy = false
        }
    }

    private func enable() async {
        guard isAllowed(), target() != nil else { return }
        isBusy = true
        notice = nil
        let captured = generation
        let granted = await permission.requestAuthorization()
        isBusy = false
        guard captured == generation else { return }
        guard granted else {
            // Nothing is registered or sent without permission.
            notice = .permissionDenied
            return
        }
        guard isAllowed(), target() != nil else { return }
        store.isEnabled = true
        isEnabled = true
        registering.registerForRemoteNotifications()
    }

    /// Ties the intent to one (origin, actor): another account or server never inherits it.
    func bind(account: String?) {
        guard let account else { return }
        let key = Self.fingerprint(account)
        if let bound = store.account, bound != key, isEnabled || store.registeredFingerprint != nil {
            // The old account's session is gone; the APNs unregistration invalidates its token on hestia's next send.
            stop(target: nil)
        }
        store.account = key
    }

    // MARK: - Lifecycle

    /// Foreground or a fresh session: ask iOS for the current token again. It is posted only if it changed.
    func refresh() {
        guard isEnabled, isAllowed(), target() != nil else { return }
        registering.registerForRemoteNotifications()
    }

    /// iOS handed over an APNs token.
    func didRegister(deviceToken: Data) {
        guard isEnabled else { return }
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        guard hex.count == 64 else {
            notice = .failed
            return
        }
        desiredToken = hex
        startUpload()
    }

    func didFailToRegister() {
        guard isEnabled else { return }
        notice = .failed
    }

    /// Toggle off, unpair, logout, or a removed grant: clear the intent, delete the registration on hestia
    /// with `target` (when there is one), then unregister from APNs. Returns the newest pending write,
    /// this cleanup or an earlier one.
    @discardableResult
    func stop(target stopTarget: AlarmSessionTarget?) -> Task<Void, Never>? {
        let deleting = mayBeRegistered || uploadTask != nil
        generation += 1
        let captured = generation
        // An in-flight POST is left to finish: cancelling it would not stop hestia from committing it late.
        uploadTask = nil
        desiredToken = nil
        notice = nil
        isEnabled = false
        store.isEnabled = false
        store.registeredFingerprint = nil
        mayBeRegistered = false
        guard deleting else {
            registering.unregisterForRemoteNotifications()
            return lastWrite
        }
        let installID = store.installID
        let api = api
        return enqueueWrite { [weak self] in
            if let api, let stopTarget {
                try? await api.unregisterAlarmPush(installID: installID, at: stopTarget)
            }
            // A re-enable while the delete was in flight keeps its own APNs registration.
            guard let self, captured == generation, !isEnabled else { return }
            registering.unregisterForRemoteNotifications()
        }
    }

    // MARK: - Upload

    private func startUpload() {
        guard uploadTask == nil else { return }
        let captured = generation
        uploadTask = enqueueWrite { [weak self] in
            await self?.upload(generation: captured)
        }
    }

    private func enqueueWrite(_ write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastWrite
        let task = Task {
            await previous?.value
            await write()
        }
        lastWrite = task
        return task
    }

    /// Waits, at most `limit`, for the writes pending now. A logout joins this before it revokes the
    /// bearer those writes use.
    func joinPendingWrites(limit: Duration = .seconds(5)) -> Task<Void, Never>? {
        guard let lastWrite else { return nil }
        let sleep = sleep
        return Task {
            let (settled, signal) = AsyncStream.makeStream(of: Void.self)
            Task {
                await lastWrite.value
                signal.finish()
            }
            let timer = Task {
                try? await sleep(limit)
                signal.finish()
            }
            for await _ in settled {}
            timer.cancel()
        }
    }

    private func upload(generation captured: Int) async {
        defer { if captured == generation { uploadTask = nil } }
        while captured == generation, let token = desiredToken {
            guard isEnabled, isAllowed(), let api, let target = target() else { return }
            let fingerprint = registrationFingerprint(token: token, target: target)
            if store.registeredFingerprint == fingerprint {
                if desiredToken == token { desiredToken = nil }
                continue
            }
            let registration = AlarmPushRegistration(installID: store.installID, token: token, environment: environment)
            mayBeRegistered = true
            do {
                try await api.registerAlarmPush(registration, at: target)
                guard captured == generation else { return }
                // Only the origin this POST used is recorded; another server posts again.
                if self.target()?.origin == target.origin { store.registeredFingerprint = fingerprint }
                notice = nil
                if desiredToken == token { desiredToken = nil }
            } catch {
                guard captured == generation else { return }
                desiredToken = nil
                switch error as? AlarmAPIError {
                case .unavailable, .forbidden:
                    // An older hestia, or no alarm.view: nothing to deliver to this iPhone.
                    stop(target: nil)
                    notice = .unavailable
                case .unauthorized:
                    // The session ended; the next sign-in's refresh posts again.
                    return
                default:
                    // Transient: the next foreground asks iOS for the token and posts again.
                    notice = .failed
                }
                return
            }
        }
    }

    private func registrationFingerprint(token: String, target: AlarmSessionTarget) -> String {
        // The session bearer stays out: a new sign-in of the same account keeps hestia's registration.
        Self.fingerprint([target.origin.absoluteString, store.installID, environment.rawValue, token]
            .joined(separator: "\n"))
    }

    private static func fingerprint(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension AlarmPushRegistrar.Notice {
    var message: LocalizedStringResource {
        switch self {
        case .permissionDenied: "To get alarm notifications, allow notifications for Vesta in iOS Settings."
        case .failed: "Couldn’t turn on alarm notifications. Try again."
        case .unavailable: "Alarm notifications aren’t available on this server."
        }
    }
}
