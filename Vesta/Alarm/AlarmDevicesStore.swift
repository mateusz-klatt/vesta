import Foundation
import Observation

/// Presence devices on the alarm screen (hestia #453): the enrolled devices, and removing one.
///
/// One store lives as long as the session, so a removal in flight survives closing and reopening the
/// screen. The list loads when the screen opens and on pull to refresh; nothing polls. Loads are newest-wins
/// and one removal runs at a time. `clear()` (or a session change seen through `isCurrent`) makes every late
/// response a no-op.
@MainActor
@Observable
final class AlarmDevicesStore {
    enum Failure: Equatable {
        case load, remove, unsupported, forbidden, rateLimited
    }

    /// Nil until the first list arrives.
    private(set) var devices: [AlarmDeviceWire]?
    private(set) var isLoading = false
    private(set) var failure: Failure?
    /// The device whose removal waits for this confirmation.
    private(set) var pendingRemoval: AlarmDeviceWire?
    /// The device a removal is in flight for. Other Remove and confirm taps are ignored meanwhile.
    private(set) var removing: String?
    /// hestia answered the last removal with the alarm armed.
    private(set) var armedByRemoval = false
    private(set) var isCleared = false

    @ObservationIgnored private let api: any AlarmDevicesAPI
    @ObservationIgnored let target: AlarmSessionTarget
    @ObservationIgnored private let canManageNow: @MainActor () -> Bool
    /// Hides everything for now without giving up what was loaded.
    @ObservationIgnored private let isPaused: @MainActor () -> Bool
    @ObservationIgnored private let isCurrent: @MainActor () -> Bool
    @ObservationIgnored private let onForbidden: @MainActor () -> Void
    @ObservationIgnored private let onUnauthorized: @MainActor () -> Void
    /// hestia confirmed that a device is gone. Called even after `clear()`: the owner checks the session.
    @ObservationIgnored private let onRemoved: @MainActor (String) -> Void
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadRevision = 0

    init(api: any AlarmDevicesAPI,
         target: AlarmSessionTarget,
         canManage: @escaping @MainActor () -> Bool,
         isPaused: @escaping @MainActor () -> Bool = { false },
         isCurrent: @escaping @MainActor () -> Bool = { true },
         onForbidden: @escaping @MainActor () -> Void = {},
         onUnauthorized: @escaping @MainActor () -> Void = {},
         onRemoved: @escaping @MainActor (String) -> Void = { _ in }) {
        self.api = api
        self.target = target
        canManageNow = canManage
        self.isPaused = isPaused
        self.isCurrent = isCurrent
        self.onForbidden = onForbidden
        self.onUnauthorized = onUnauthorized
        self.onRemoved = onRemoved
    }

    /// Listing and removal require `alarm.view`, `alarm.control`, and `system.manage_users`.
    var hasManagementAccess: Bool { !isCleared && canManageNow() }

    var canManage: Bool { hasManagementAccess && failure != .forbidden && !isPaused() }

    /// The message to show. Without access it says why nothing is listed.
    var notice: Failure? { canManage ? failure : .forbidden }

    /// True when the first list failed in a way a manual retry can recover from.
    var canRetryInitialLoad: Bool {
        devices == nil && canManage && !isLoading && notice != nil && notice != .unsupported
    }

    /// The removal dialog. It goes away with the grant.
    var isConfirmingRemoval: Bool { pendingRemoval != nil && canManage }

    // MARK: - Loading

    /// The user pulled to refresh: notices about an earlier removal go away.
    func load() async {
        armedByRemoval = false
        if failure == .remove { failure = nil }
        await reload()
    }

    /// The screen closed: what it showed goes away. A removal still in flight reports when the screen opens again.
    func screenClosed() {
        pendingRemoval = nil
        armedByRemoval = false
        if failure == .remove { failure = nil }
    }

    /// The screen opened, or a removal finished. Reads the list. A newer reload or a clear discards this
    /// one's result; if the read fails, the old list stays.
    func reload() async {
        guard hasManagementAccess, isCurrent() else { return }
        loadRevision += 1
        let revision = loadRevision
        let captured = generation
        isLoading = true
        defer { if revision == loadRevision, captured == generation { isLoading = false } }
        do {
            let loaded = try await api.alarmDevices(at: target)
            guard isLive(captured), revision == loadRevision else { return }
            guard canManageNow() else { return accessLost() }
            devices = loaded
            if failure != .remove { failure = nil }
        } catch {
            guard isLive(captured) else { return }
            // A refusal counts even from an older read: only a read started after it may show the rows again.
            let refusal = error as? AlarmAPIError
            guard revision == loadRevision || refusal == .forbidden || refusal == .unauthorized else { return }
            handle(error, as: .load)
        }
    }

    // MARK: - Removing

    /// A Remove tap. The removal waits for confirmation.
    func requestRemoval(_ device: AlarmDeviceWire) {
        guard canManage, removing == nil else { return }
        pendingRemoval = device
    }

    func cancelRemoval() {
        pendingRemoval = nil
    }

    /// The dialog's button. The device comes from the button and is reserved before this returns, so the
    /// dialog clearing `pendingRemoval` as it dismisses cannot lose the choice and a second tap sends nothing.
    @discardableResult
    func confirmRemoval(_ device: AlarmDeviceWire) -> Task<Void, Never>? {
        pendingRemoval = nil
        guard canManage, removing == nil else { return nil }
        removing = device.deviceId
        let captured = generation
        return Task { await remove(device.deviceId, generation: captured) }
    }

    private func remove(_ id: String, generation captured: Int) async {
        guard await sendRemoval(id, generation: captured) else { return }
        await reload()
    }

    /// Sends one removal. True when the device is no longer enrolled.
    private func sendRemoval(_ id: String, generation captured: Int) async -> Bool {
        defer { removing = nil }
        guard isLive(captured), canManage else { return false }
        let armed: Bool
        do {
            armed = try await api.unenrollAlarmDevice(id: id, at: target).effectiveArmed
        } catch AlarmAPIError.notFound {
            // Already removed elsewhere (404 `alarm_device_missing`): show hestia's current list.
            armed = false
        } catch {
            if isLive(captured) { handle(error, as: .remove) }
            return false
        }
        // The alarm may have armed, and this iPhone may have been the device.
        onRemoved(id)
        guard isLive(captured) else { return false }
        failure = nil
        armedByRemoval = armed
        devices?.removeAll { $0.deviceId == id }
        return true
    }

    // MARK: - Lifecycle

    /// A grant was withdrawn. Discard its list, confirmation, and any pending responses.
    func revokeAccess() {
        generation += 1
        hideList()
        failure = nil
        armedByRemoval = false
    }

    /// The session changed: nothing loads or changes any more.
    func clear() {
        generation += 1
        isCleared = true
        isLoading = false
        removing = nil
        pendingRemoval = nil
    }

    /// Nothing is listed any more, and a read already under way cannot bring the rows back.
    private func accessLost() {
        hideList()
        failure = .forbidden
    }

    private func hideList() {
        loadRevision += 1
        isLoading = false
        devices = nil
        pendingRemoval = nil
    }

    private func isLive(_ captured: Int) -> Bool {
        captured == generation && !isCleared && isCurrent()
    }

    private func handle(_ error: any Error, as kind: Failure) {
        if error is CancellationError { return }
        switch error as? AlarmAPIError {
        case .unauthorized:
            onUnauthorized()
        case .forbidden:
            accessLost()
            onForbidden()
        case .unavailable:
            failure = .unsupported
        case .rateLimited:
            failure = .rateLimited
        default:
            failure = kind
        }
    }
}

extension AlarmDevicesStore.Failure {
    var message: LocalizedStringResource {
        switch self {
        case .load: "Couldn’t load presence devices. Try again."
        case .remove: "Couldn’t remove the device. Try again."
        case .unsupported: "Your server doesn’t support this yet."
        case .forbidden: "You don’t have access to presence devices."
        case .rateLimited: "Too many requests. Try again later."
        }
    }
}
