import Foundation
import Observation

/// The alarm screen (hestia #436): status, the event list, acknowledgements, and the mode.
///
/// hestia enforces the quorum and timing; this store only shows what it reports and sends the
/// user's choices. Loads are newest-wins, mode changes and acknowledgements are single-flight, and
/// `clear()` (or a session change seen through `isCurrent`) makes every late response a no-op.
@MainActor
@Observable
final class AlarmStore {
    enum Failure: Equatable {
        case load, mode, acknowledge, rateLimited, unavailable
    }

    private(set) var status: AlarmStatusWire?
    private(set) var events: [AlarmEventRecordWire] = []
    private(set) var nextCursor: String?
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    /// The mode a request is changing to. Other mode and confirm taps are ignored meanwhile.
    private(set) var changingMode: AlarmSettableMode?
    private(set) var acknowledging: Set<String> = []
    private(set) var failure: Failure?
    /// Arming or disarming waits for this confirmation.
    private(set) var pendingConfirmation: AlarmSettableMode?
    private(set) var isCleared = false

    @ObservationIgnored private let api: any AlarmAPI
    @ObservationIgnored private let target: AlarmSessionTarget
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let canControlNow: @MainActor () -> Bool
    @ObservationIgnored private let isCurrent: @MainActor () -> Bool
    @ObservationIgnored private let onForbidden: @MainActor () -> Void
    @ObservationIgnored private let onUnauthorized: @MainActor () -> Void
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadRevision = 0

    init(api: any AlarmAPI,
         target: AlarmSessionTarget,
         pageSize: Int = AlarmContract.eventsPageSize,
         canControl: @escaping @MainActor () -> Bool,
         isCurrent: @escaping @MainActor () -> Bool = { true },
         onForbidden: @escaping @MainActor () -> Void = {},
         onUnauthorized: @escaping @MainActor () -> Void = {}) {
        self.api = api
        self.target = target
        self.pageSize = pageSize
        canControlNow = canControl
        self.isCurrent = isCurrent
        self.onForbidden = onForbidden
        self.onUnauthorized = onUnauthorized
    }

    /// `alarm.control`: without it the mode and acknowledgements are read-only.
    var canControl: Bool { !isCleared && canControlNow() }

    var hasMoreEvents: Bool { nextCursor != nil }

    // MARK: - Loading

    /// Loads the status and the first page of events. A newer load or a clear discards this one's result.
    func load() async {
        guard !isCleared else { return }
        loadRevision += 1
        let revision = loadRevision
        let captured = generation
        isLoading = true
        defer { if revision == loadRevision, captured == generation { isLoading = false } }
        do {
            async let statusRequest = api.alarmStatus(at: target)
            async let pageRequest = api.alarmEvents(cursor: nil, limit: pageSize, at: target)
            let (loadedStatus, page) = try await (statusRequest, pageRequest)
            guard isLive(captured), revision == loadRevision else { return }
            status = loadedStatus
            events = page.events
            nextCursor = page.nextCursor
            if failure == .load || failure == .unavailable || failure == .rateLimited { failure = nil }
        } catch {
            guard isLive(captured), revision == loadRevision else { return }
            handle(error, as: .load)
        }
    }

    /// A live `alarm` frame or a push received in the foreground.
    func liveEventReceived() {
        guard !isCleared else { return }
        Task { [weak self] in await self?.load() }
    }

    func loadMore() async {
        guard !isCleared, !isLoadingMore, !isLoading, let cursor = nextCursor else { return }
        let captured = generation
        let revision = loadRevision
        isLoadingMore = true
        defer { if captured == generation { isLoadingMore = false } }
        do {
            let page = try await api.alarmEvents(cursor: cursor, limit: pageSize, at: target)
            // A reload since this page was requested replaced the list and its cursor.
            guard isLive(captured), revision == loadRevision, nextCursor == cursor else { return }
            let known = Set(events.map(\.id))
            events += page.events.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
        } catch {
            guard isLive(captured) else { return }
            handle(error, as: .load)
        }
    }

    // MARK: - Mode

    /// A mode tap. Auto applies at once; arming and disarming ask for confirmation first.
    func requestMode(_ mode: AlarmSettableMode) {
        guard canControl, changingMode == nil, status?.mode != mode.mode else { return }
        if mode == .auto {
            startMode(mode)
        } else {
            pendingConfirmation = mode
        }
    }

    /// The dialog's button. The mode comes from the button and is reserved before this returns, so the
    /// dialog clearing `pendingConfirmation` as it dismisses cannot lose the choice.
    @discardableResult
    func confirmMode(_ mode: AlarmSettableMode) -> Task<Void, Never>? {
        pendingConfirmation = nil
        return startMode(mode)
    }

    func cancelPendingMode() {
        pendingConfirmation = nil
    }

    /// Sends one mode change. A second tap while it is in flight sends nothing.
    func setMode(_ mode: AlarmSettableMode) async {
        await startMode(mode)?.value
    }

    @discardableResult
    private func startMode(_ mode: AlarmSettableMode) -> Task<Void, Never>? {
        guard canControl, changingMode == nil else { return nil }
        changingMode = mode
        let captured = generation
        return Task { await sendMode(mode, generation: captured) }
    }

    private func sendMode(_ mode: AlarmSettableMode, generation captured: Int) async {
        defer { if captured == generation { changingMode = nil } }
        guard isLive(captured) else { return }
        do {
            let result = try await api.setAlarmMode(mode, at: target)
            guard isLive(captured) else { return }
            invalidateReads()
            if let status {
                self.status = AlarmStatusWire(
                    mode: result.mode, modeSetBy: status.modeSetBy, modeSetAt: status.modeSetAt,
                    effectiveArmed: result.effectiveArmed, household: result.household,
                    members: status.members, lastEvent: status.lastEvent
                )
            }
            failure = nil
            // Who set it and when come from hestia's status.
            liveEventReceived()
        } catch {
            guard isLive(captured) else { return }
            handle(error, as: .mode)
        }
    }

    // MARK: - Acknowledge

    func acknowledge(_ event: AlarmEventRecordWire) async {
        guard canControl, event.canAcknowledge, !acknowledging.contains(event.id) else { return }
        let captured = generation
        acknowledging.insert(event.id)
        defer { if captured == generation { acknowledging.remove(event.id) } }
        do {
            let updated = try await api.acknowledgeAlarmEvent(id: event.id, at: target)
            guard isLive(captured) else { return }
            let wasLoading = isLoading
            invalidateReads()
            replace(updated)
            failure = nil
            if wasLoading { liveEventReceived() }
        } catch {
            guard isLive(captured) else { return }
            if case .conflict = error as? AlarmAPIError {
                // Already acknowledged elsewhere, or no longer acknowledgeable: show hestia's current list.
                liveEventReceived()
                return
            }
            if case .notFound = error as? AlarmAPIError {
                liveEventReceived()
                return
            }
            handle(error, as: .acknowledge)
        }
    }

    /// A read that started before a write finished may hold the state from before it: discard its result.
    private func invalidateReads() {
        loadRevision += 1
        isLoading = false
    }

    private func replace(_ event: AlarmEventRecordWire) {
        if let index = events.firstIndex(where: { $0.id == event.id }) { events[index] = event }
        if let status, status.lastEvent?.id == event.id {
            self.status = AlarmStatusWire(
                mode: status.mode, modeSetBy: status.modeSetBy, modeSetAt: status.modeSetAt,
                effectiveArmed: status.effectiveArmed, household: status.household,
                members: status.members, lastEvent: event
            )
        }
    }

    // MARK: - Lifecycle

    /// The screen closed or the session changed: nothing loads or changes any more.
    func clear() {
        generation += 1
        isCleared = true
        isLoading = false
        isLoadingMore = false
        changingMode = nil
        acknowledging = []
        pendingConfirmation = nil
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
            onForbidden()
        case .unavailable:
            failure = .unavailable
        case .rateLimited:
            failure = .rateLimited
        default:
            failure = kind
        }
    }
}

extension AlarmStore.Failure {
    var message: LocalizedStringResource {
        switch self {
        case .load: "Couldn’t load the alarm. Try again."
        case .mode: "Couldn’t change the alarm mode. Try again."
        case .acknowledge: "Couldn’t acknowledge the event. Try again."
        case .rateLimited: "Too many changes. Wait a moment and try again."
        case .unavailable: "The alarm isn’t available on this server."
        }
    }
}
