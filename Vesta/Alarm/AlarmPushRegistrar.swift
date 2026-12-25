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
    var registration: AlarmPushBinding? { get set }
    /// A random per-installation id, created on first use.
    var installID: String { get }
}

struct AlarmPushBinding: Codable, Equatable {
    enum State: String, Codable {
        case pending, registered, legacyPending, legacy
    }

    enum Confirmation: Codable, Equatable {
        case scoped(String)
        case legacy
    }

    let sessionKey: String
    let id: String
    var state: State
    var origin: URL? = nil
    var confirmed: Confirmation? = nil
    /// IDs sent by earlier sign-ins whose reply never arrived, newest last. hestia may hold one of them until an upload
    /// is confirmed.
    var unconfirmed: [String]? = nil
    /// Legacy fallback hit `.unavailable`, so the next foreground tries scoped again without marking `id` as pending.
    /// Kept optional alongside `state == .legacyPending` so older builds decode the binding without losing `confirmed`/`unconfirmed`.
    var retryScoped: Bool? = nil

    private static let maximumUnconfirmed = 4

    /// What a binding that replaces this one must keep accepting.
    var unconfirmedForReplacement: [String]? {
        let existing = unconfirmed ?? []
        let ids = state == .pending ? existing.filter { $0 != id } + [id] : existing
        return ids.isEmpty ? nil : Array(ids.suffix(Self.maximumUnconfirmed))
    }

    var scopedID: String? { state == .legacyPending || state == .legacy ? nil : id }

    // Older persisted bindings inferred confirmation from the upload state.
    var lastConfirmed: Confirmation? {
        if let confirmed { return confirmed }
        switch state {
        case .registered: return .scoped(id)
        case .legacy: return .legacy
        case .pending, .legacyPending: return nil
        }
    }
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
    /// The permission prompt is open; the switch is disabled so a double tap acts once.
    private(set) var isBusy = false
    private(set) var notice: Notice?

    @ObservationIgnored private let api: (any AlarmPushAPI)?
    @ObservationIgnored private let permission: any NotificationPermissionRequesting
    @ObservationIgnored private let registering: any RemoteNotificationRegistering
    @ObservationIgnored private let store: any AlarmPushPreferenceStoring
    @ObservationIgnored private let environment: AlarmPushRegistration.Environment
    /// The actor's session a registration may use now, or nil when none may be sent.
    @ObservationIgnored var target: @MainActor () -> AlarmSessionTarget? = { nil }
    /// Whether this session meets the server's alarm access rule.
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
        mayBeRegistered = store.isEnabled || store.registeredFingerprint != nil || store.registration != nil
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
            // The delete is queued, not awaited: a slow hestia must not block switching back on.
            stop(target: target())
        }
    }

    private func enable() async {
        guard isAllowed(), let target = target() else { return }
        isBusy = true
        notice = nil
        let captured = generation
        let granted = await permission.requestAuthorization()
        guard captured == generation else { return }
        isBusy = false
        guard granted else {
            // Nothing is registered or sent without permission.
            notice = .permissionDenied
            return
        }
        guard isAllowed(), self.target() == target else { return }
        store.isEnabled = true
        isEnabled = true
        registering.registerForRemoteNotifications()
    }

    /// Ties the intent to one (origin, actor): another account or server never inherits it.
    func bind(account: String?) {
        guard let account else { return }
        let key = Self.fingerprint(account)
        if let bound = store.account, bound != key, isEnabled || mayBeRegistered {
            // The old account's session is gone; the APNs unregistration invalidates its token on hestia's next send.
            stop(target: nil)
        }
        store.account = key
    }

    /// A replacement may fail. Keep accepting alerts for the last registration hestia confirmed.
    func acceptsAlert(registrationID: String?, at origin: URL) -> Bool {
        guard isEnabled else { return false }
        let binding = store.registration
        if let boundOrigin = binding?.origin, !OriginMatcher.matches(boundOrigin, origin) { return false }
        // hestia may have stored a replacement whose reply was lost. Only hestia can echo this iPhone's random ID.
        if let registrationID, binding?.scopedID == registrationID
            || binding?.unconfirmed?.contains(registrationID) == true { return true }
        switch lastConfirmedRegistration(binding) {
        case .scoped(let id): return registrationID == id
        case .legacy: return registrationID == nil
        case nil: return false
        }
    }

    private func lastConfirmedRegistration(_ binding: AlarmPushBinding?) -> AlarmPushBinding.Confirmation? {
        if let confirmed = binding?.lastConfirmed { return confirmed }
        // Before scoped push, only the legacy registration's fingerprint was saved.
        if binding == nil, store.registeredFingerprint != nil { return .legacy }
        return nil
    }

    func sessionDidChange() {
        generation += 1
        isBusy = false
        desiredToken = nil
        uploadTask = nil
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

    /// Toggle off, unpair, logout, or a removed grant: clear the intent, unregister from APNs at once, and
    /// queue the delete on hestia with `target` (when there is one). Returns the newest pending write,
    /// this delete or an earlier one.
    @discardableResult
    func stop(target stopTarget: AlarmSessionTarget?) -> Task<Void, Never>? {
        let deleting = mayBeRegistered || uploadTask != nil
        let binding = store.registration
        generation += 1
        // An in-flight POST is left to finish: cancelling it would not stop hestia from committing it late.
        uploadTask = nil
        desiredToken = nil
        notice = nil
        isBusy = false
        isEnabled = false
        store.isEnabled = false
        store.registeredFingerprint = nil
        store.registration = nil
        mayBeRegistered = false
        // Right away, not after the writes: hestia may be slow, and alerts must end now. A later re-enable
        // registers again.
        registering.unregisterForRemoteNotifications()
        guard deleting, let api, let stopTarget else { return lastWrite }
        if let origin = binding?.origin, !OriginMatcher.matches(origin, stopTarget.origin) { return lastWrite }
        let sameSignIn = binding?.sessionKey == sessionKey(for: stopTarget)
        let registrationID = sameSignIn ? binding?.scopedID : nil
        let needsUnscopedDelete = !sameSignIn || binding?.state != .registered
        let installID = store.installID
        return enqueueWrite {
            if let registrationID {
                do {
                    try await api.unregisterAlarmPush(installID: installID, registrationID: registrationID, at: stopTarget)
                } catch AlarmAPIError.pushRegistrationUnsupported {
                    // A rolled-back server can still delete by install ID.
                    try? await api.unregisterAlarmPush(installID: installID, registrationID: nil, at: stopTarget)
                    return
                } catch {
                    // If the binding was uncertain, still try the delete by install ID below.
                }
            }
            guard needsUnscopedDelete else { return }
            // This also removes the confirmed or unreplaced registration. Every later POST waits for this delete.
            try? await api.unregisterAlarmPush(installID: installID, registrationID: nil, at: stopTarget)
        }
    }

    // MARK: - Upload

    private func startUpload() {
        guard uploadTask == nil, let target = target() else { return }
        let captured = generation
        uploadTask = enqueueWrite { [weak self] in
            await self?.upload(generation: captured, to: target)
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

    private func upload(generation captured: Int, to target: AlarmSessionTarget) async {
        defer { if captured == generation { uploadTask = nil } }
        while canFinishUpload(captured, target: target), let api, let token = desiredToken {
            let key = sessionKey(for: target)
            let previous = store.registration
            let sameOrigin = previous?.origin.map { OriginMatcher.matches($0, target.origin) } ?? true
            var binding = (sameOrigin && previous?.sessionKey == key ? previous : nil)
                ?? AlarmPushBinding(sessionKey: key, id: Self.newRegistrationID(), state: .pending,
                                    unconfirmed: sameOrigin ? previous?.unconfirmedForReplacement : nil)
            binding.confirmed = sameOrigin ? lastConfirmedRegistration(previous) : nil
            binding.origin = target.origin
            let fingerprint = registrationFingerprint(token: token, target: target, registrationID: binding.id)
            if store.registeredFingerprint == fingerprint, binding.state == .registered || binding.state == .legacy {
                if previous != binding { store.registration = binding }
                if desiredToken == token { desiredToken = nil }
                continue
            }
            // An earlier upload of this ID may have reached hestia without its reply.
            let wasUncertain = previous?.id == binding.id && previous?.state == .pending
            let tryScoped = binding.scopedID != nil || binding.retryScoped == true
            binding.retryScoped = nil
            binding.state = tryScoped ? .pending : .legacyPending
            store.registration = binding
            var registration = AlarmPushRegistration(installID: store.installID, token: token, environment: environment,
                                                     registrationID: binding.scopedID)
            mayBeRegistered = true
            do {
                do {
                    try await api.registerAlarmPush(registration, at: target)
                } catch AlarmAPIError.pushRegistrationUnsupported where registration.registrationID != nil {
                    guard canFinishUpload(captured, target: target) else {
                        // A same-account re-auth can supersede this upload before the rejection returns.
                        // Clear the rejected .pending state if this exact attempt is still stored, so the next
                        // sign-in does not copy an explicitly rejected ID into unconfirmed.
                        if var stored = store.registration,
                           stored.id == binding.id,
                           stored.sessionKey == binding.sessionKey,
                           stored.state == .pending {
                            if wasUncertain { stored.unconfirmed = stored.unconfirmedForReplacement }
                            stored.state = .legacyPending
                            stored.retryScoped = true
                            store.registration = stored
                        }
                        return
                    }
                    if wasUncertain { binding.unconfirmed = binding.unconfirmedForReplacement }
                    binding.state = .legacyPending
                    store.registration = binding
                    registration.registrationID = nil
                    try await api.registerAlarmPush(registration, at: target)
                }
                guard canFinishUpload(captured, target: target) else { return }
                // hestia confirms with ok:true and only echoes the ID in alerts.
                binding.state = registration.registrationID == nil ? .legacy : .registered
                binding.confirmed = registration.registrationID.map { .scoped($0) } ?? .legacy
                binding.unconfirmed = nil
                store.registration = binding
                store.registeredFingerprint = fingerprint
                notice = nil
                if desiredToken == token { desiredToken = nil }
            } catch {
                guard canFinishUpload(captured, target: target) else { return }
                desiredToken = nil
                switch error as? AlarmAPIError {
                case .unavailable:
                    // Perhaps only a rollback. The choice stays, and the next foreground tries again, with an ID first.
                    // If this attempt already fell back to legacy after pushRegistrationUnsupported, keep state at
                    // .legacyPending (backward-compatible for older builds) with retryScoped = true so the next
                    // foreground retries scoped without treating the explicitly rejected ID as stored on hestia.
                    // A 403 is handled like any failure: only hestia's permission list ends the choice.
                    if registration.registrationID == nil {
                        binding.state = .legacyPending
                        binding.retryScoped = true
                    } else {
                        binding.state = .pending
                        binding.retryScoped = nil
                    }
                    store.registration = binding
                    notice = .unavailable
                case .unauthorized:
                    // The session ended; the next sign-in's refresh posts again.
                    return
                default:
                    // The next foreground asks iOS for the token and posts again.
                    notice = .failed
                }
                return
            }
        }
    }

    private func canFinishUpload(_ captured: Int, target: AlarmSessionTarget) -> Bool {
        captured == generation && isEnabled && isAllowed() && self.target() == target
    }

    private func sessionKey(for target: AlarmSessionTarget) -> String {
        Self.fingerprint([target.origin.absoluteString, target.sessionID?.uuidString ?? target.token].joined(separator: "\n"))
    }

    private func registrationFingerprint(token: String, target: AlarmSessionTarget, registrationID: String) -> String {
        Self.fingerprint([target.origin.absoluteString, store.installID, environment.rawValue, registrationID, token]
            .joined(separator: "\n"))
    }

    private static func newRegistrationID() -> String { UUID().uuidString.lowercased() }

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

    var offersOpenSettings: Bool {
        switch self {
        case .permissionDenied: true
        case .failed, .unavailable: false
        }
    }
}
