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
        /// hestia refused a read, a mode change, or an acknowledgement with 403.
        case forbidden, modeRefused, acknowledgeRefused
        /// A choice about a member that Auto doesn't count was not saved, or was refused with 403.
        case member, memberRefused
    }

    enum AckAllNotice: Equatable {
        case listChanged, failed, refused, rateLimited(seconds: Int?)
    }

    struct AckAllConfirmation {
        let boundaryID: String
        fileprivate let access: Int
        fileprivate let feature: Int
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
    /// Leaving a member out, or taking that back, waits for this confirmation.
    private(set) var pendingLeaveOut: AlarmLeaveOut?
    /// The member a choice is in flight for, until the status after it is read. Other such taps are ignored meanwhile.
    private(set) var changingMember: String?
    private(set) var pendingAckAll: AckAllConfirmation?
    private(set) var ackAllNotice: AckAllNotice?
    @ObservationIgnored private var ackAllFeatureRevision = 0
    private(set) var isCleared = false
    /// hestia refused a read: nothing is shown or offered until the grants are confirmed and a read succeeds.
    var isRefused: Bool { refusal.isRefused }

    @ObservationIgnored private let refusal: AlarmReadRefusal
    @ObservationIgnored private let ackAll: AlarmAckAllState
    @ObservationIgnored private let supportsMemberContract: @MainActor () -> Bool
    @ObservationIgnored private let controlGeneration: @MainActor () -> Int
    @ObservationIgnored private let onAckAllAfterClose: @MainActor () -> Void

    @ObservationIgnored private let api: any AlarmAPI
    @ObservationIgnored private let target: AlarmSessionTarget
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let canControlNow: @MainActor () -> Bool
    @ObservationIgnored private let isCurrent: @MainActor () -> Bool
    @ObservationIgnored private let onForbidden: @MainActor () -> Void
    @ObservationIgnored private let onUnauthorized: @MainActor () -> Void
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadRevision = 0
    @ObservationIgnored private var resetRequested = false
    @ObservationIgnored private var refreshAgain = false
    /// A refresh was started from a callback but its read hasn't begun; that read covers later callbacks too.
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private var loadMoreWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private let needsPolling: @MainActor () -> Bool
    @ObservationIgnored private let verifyAccess: @MainActor () async -> Void
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Presence devices, when this build has their client.
    /// They belong to the session, so closing this screen does not clear them.
    @ObservationIgnored let devices: AlarmDevicesStore?

    /// True when the first load failed in a way a manual retry can recover from.
    var canRetryInitialLoad: Bool {
        status == nil && !isLoading && failure != nil && failure != .unavailable && failure != .forbidden
    }

    static let pollInterval = Duration.seconds(30)

    init(api: any AlarmAPI,
         target: AlarmSessionTarget,
         pageSize: Int = AlarmContract.eventsPageSize,
         canControl: @escaping @MainActor () -> Bool,
         isCurrent: @escaping @MainActor () -> Bool = { true },
         needsPolling: @escaping @MainActor () -> Bool = { false },
         verifyAccess: @escaping @MainActor () async -> Void = {},
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onForbidden: @escaping @MainActor () -> Void = {},
         onUnauthorized: @escaping @MainActor () -> Void = {},
         devices: AlarmDevicesStore? = nil,
         refusal: AlarmReadRefusal? = nil,
         ackAll: AlarmAckAllState? = nil,
         supportsMemberContract: @escaping @MainActor () -> Bool = { false },
         controlGeneration: @escaping @MainActor () -> Int = { 0 },
         onAckAllAfterClose: @escaping @MainActor () -> Void = {}) {
        self.api = api
        self.target = target
        self.pageSize = pageSize
        canControlNow = canControl
        self.isCurrent = isCurrent
        self.needsPolling = needsPolling
        self.verifyAccess = verifyAccess
        self.sleep = sleep
        self.onForbidden = onForbidden
        self.onUnauthorized = onUnauthorized
        self.devices = devices
        self.ackAll = ackAll ?? AlarmAckAllState()
        self.supportsMemberContract = supportsMemberContract
        self.controlGeneration = controlGeneration
        self.onAckAllAfterClose = onAckAllAfterClose
        let refusal = refusal ?? AlarmReadRefusal()
        self.refusal = refusal
        failure = refusal.isRefused ? .forbidden : nil
    }

    /// `alarm.control`: without it the mode and acknowledgements are read-only.
    var canControl: Bool { !isCleared && !isRefused && canControlNow() }
    var showsPresenceDevices: Bool { !isCleared && !isRefused && devices?.hasManagementAccess == true }
    /// Leaving a member out takes the same grants as managing presence devices.
    private var canManageMembers: Bool { showsPresenceDevices }
    var isConfirmingLeaveOut: Bool { pendingLeaveOut != nil && canManageMembers }
    /// The arm or disarm dialog. It goes away with the grant.
    var isConfirming: Bool { pendingConfirmation != nil && canControl }
    private var supportsAckAll: Bool { supportsMemberContract() && !ackAll.isUnsupported }
    /// The newest loaded fire, acknowledged or not: bulk acknowledgement covers the history through it.
    private var ackAllBoundary: AlarmEventRecordWire? {
        events.filter { $0.state == .fired }.max { $0.precedes($1) }
    }
    /// False when hestia would acknowledge nothing. Pages that aren't loaded yet may hold eligible events.
    var canAcknowledgeAll: Bool {
        guard canControl, supportsAckAll, events.contains(where: \.canAcknowledge),
              let boundary = ackAllBoundary, boundary.id != ackAll.settledBoundaryID else { return false }
        return events.contains { $0.isAcknowledged(through: boundary) } || (hasMoreEvents && boundary.fireAt != nil)
    }
    var isConfirmingAckAll: Bool { pendingAckAll != nil && canControl && supportsAckAll }
    var isAcknowledgingAll: Bool { ackAll.isInFlight }
    var canStartAckAll: Bool { !isAcknowledgingAll && acknowledging.isEmpty && !ackAll.isWaitingToRetry }

    var hasMoreEvents: Bool { nextCursor != nil }

    // MARK: - Loading

    /// The screen opened or the user pulled to refresh: the list starts over from page one.
    func load() async {
        ackAllNotice = nil
        resetRequested = true
        await reload()
    }

    /// A live frame, a push, a poll, or a finished write: reads as many rows again as are loaded.
    /// During a reload or a Load more it only asks for one refresh afterwards, so frequent triggers
    /// cannot keep discarding a longer read.
    func refreshLive() async {
        guard !isCleared else { return }
        guard !isLoading, !isLoadingMore else {
            refreshAgain = true
            return
        }
        await reload()
    }

    /// Runs the refresh asked for meanwhile. A queued Load more goes first.
    private func startQueuedRefresh() {
        guard refreshAgain, !isCleared, !isLoading, !isLoadingMore else { return }
        refreshAgain = false
        liveEventReceived()
    }

    /// A live `alarm` frame or a push received in the foreground.
    func liveEventReceived() {
        guard !isCleared, !refreshScheduled else { return }
        refreshScheduled = true
        Task { [weak self] in
            // Another reload that began meanwhile has read everything this one was asked for.
            guard let self, refreshScheduled else { return }
            refreshScheduled = false
            await refreshLive()
        }
    }

    /// Refreshes every 30 s while no live stream reaches this screen, for example without `ioc.view`.
    /// When the stream IS open, checks permissions quietly so a withdrawn login does not leave the screen stale.
    /// The view runs it while it is visible and cancels it when it closes.
    func refreshWhileVisible() async {
        while !Task.isCancelled, !isCleared, isCurrent() {
            do {
                try await sleep(Self.pollInterval)
            } catch {
                return
            }
            guard !Task.isCancelled, !isCleared, isCurrent() else { return }
            if needsPolling() {
                await refreshLive()
            } else {
                await verifyAccess()
            }
        }
    }

    /// A cursor whose page brought nothing new. A live refresh doesn't offer it again; a pull does.
    @ObservationIgnored private var exhaustedCursor: String?

    /// Reads the status and the events from page one until they cover the rows loaded now, or page one
    /// alone for a reset. The list and its cursor change in one step; if any read fails, the old ones stay.
    /// A newer reload or a clear discards this one's result.
    private func reload() async {
        guard !isCleared else { return }
        refreshAgain = false
        refreshScheduled = false
        loadRevision += 1
        let revision = loadRevision
        let captured = generation
        // A reset cancelled by a write is carried out by the reload that follows it.
        let startsOver = resetRequested
        let wanted = startsOver ? 0 : events.count
        isLoading = true
        defer {
            if revision == loadRevision, captured == generation {
                resetRequested = false
                finishLoading()
                startQueuedRefresh()
            }
        }
        do {
            async let statusRequest = api.alarmStatus(at: target)
            async let pageRequest = readRows(covering: wanted, revision: revision, generation: captured)
            let (loadedStatus, page) = try await (statusRequest, pageRequest)
            guard isLive(captured), revision == loadRevision else { return }
            if isRefused {
                guard refusal.isAccessConfirmed else {
                    // hestia answers again: check the grants before showing anything.
                    refusal.didRetryRead = false
                    onForbidden()
                    return
                }
                refusal.isRefused = false
            }
            status = loadedStatus
            dropOutdatedQuestion()
            events = page.events
            if startsOver { exhaustedCursor = nil }
            nextCursor = page.nextCursor == exhaustedCursor ? nil : page.nextCursor
            if [.load, .unavailable, .rateLimited, .forbidden].contains(failure) { failure = nil }
        } catch {
            guard isLive(captured), revision == loadRevision else { return }
            handle(error, as: .load)
        }
    }

    private func readRows(covering wanted: Int, revision: Int, generation captured: Int) async throws -> AlarmEventsPageWire {
        var rows: [AlarmEventRecordWire] = []
        var known: Set<String> = []
        var cursor: String?
        var hasNewRows: Bool
        // No page limit, so a refresh never drops a loaded page. One without a new row ends it.
        repeat {
            let page = try await api.alarmEvents(cursor: cursor, limit: pageSize, at: target)
            guard revision == loadRevision, isLive(captured) else { throw CancellationError() }
            let newRows = page.events.filter { known.insert($0.id).inserted }
            rows += newRows
            hasNewRows = !newRows.isEmpty
            cursor = page.nextCursor
        } while cursor != nil && hasNewRows && rows.count < wanted
        return AlarmEventsPageWire(events: rows, nextCursor: cursor)
    }

    private func finishLoading() {
        isLoading = false
        loadMoreWaiter?.resume()
        loadMoreWaiter = nil
    }

    /// The next page. During a reload it waits, then continues from the reloaded cursor.
    func loadMore() async {
        guard !isCleared, !isLoadingMore, nextCursor != nil else { return }
        let captured = generation
        isLoadingMore = true
        defer {
            if captured == generation {
                isLoadingMore = false
                startQueuedRefresh()
            }
        }
        while isLive(captured) {
            if isLoading {
                // `isLoadingMore` admits one caller, so there is never a second waiter.
                await withCheckedContinuation { loadMoreWaiter = $0 }
                continue
            }
            guard let cursor = nextCursor else { return }
            let revision = loadRevision
            do {
                let page = try await api.alarmEvents(cursor: cursor, limit: pageSize, at: target)
                guard isLive(captured) else { return }
                // A reload since this page was requested replaced the list and its cursor: ask again.
                guard revision == loadRevision else { continue }
                let known = Set(events.map(\.id))
                let newRows = page.events.filter { !known.contains($0.id) }
                events += newRows
                // A page without a new row ends the list, so a repeating cursor cannot keep Load more there.
                if newRows.isEmpty { exhaustedCursor = cursor }
                nextCursor = newRows.isEmpty ? nil : page.nextCursor
                // A pull that a write cancelled before this page was asked for must not drop it again.
                resetRequested = false
                return
            } catch {
                guard isLive(captured), !(error is CancellationError) else { return }
                guard revision == loadRevision else { continue }
                handle(error, as: .load)
                return
            }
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
        guard isLive(captured), canControl else { return }
        do {
            let result = try await api.setAlarmMode(mode, at: target)
            guard isLive(captured) else { return }
            invalidateReads()
            if let status {
                self.status = AlarmStatusWire(
                    mode: result.mode, modeSetBy: status.modeSetBy, modeSetAt: status.modeSetAt,
                    effectiveArmed: result.effectiveArmed, household: result.household,
                    members: status.members, lastEvent: status.lastEvent, uncountedMembers: status.uncountedMembers
                )
                dropOutdatedQuestion()
            }
            if failure != .acknowledgeRefused, failure != .forbidden { failure = nil }
            // Who set it and when come from hestia's status.
            liveEventReceived()
        } catch {
            guard isLive(captured) else { return }
            handle(error, as: .mode)
        }
    }

    // MARK: - Members that Auto doesn't count

    /// What the button beside a member would change. Nil means no button: nobody has to confirm a member who never
    /// counted, and with nobody counted Auto can't arm, whoever is left out.
    func leaveOutChoice(for member: AlarmUncountedMemberWire) -> AlarmLeaveOut? {
        guard canManageMembers, let status else { return nil }
        switch member.status {
        case .leftOut: return .init(username: member.username, leftOut: false)
        case .missing, .held: return status.isNobodyCounted ? nil : .init(username: member.username, leftOut: true)
        case .neverCounted, .unknown: return nil
        }
    }

    func requestLeaveOut(_ choice: AlarmLeaveOut) {
        guard canManageMembers, changingMember == nil else { return }
        pendingLeaveOut = choice
    }

    func cancelLeaveOut() {
        pendingLeaveOut = nil
    }

    /// The dialog's button. The choice comes from the button and is reserved before this returns, as for a mode.
    @discardableResult
    func confirmLeaveOut(_ choice: AlarmLeaveOut) -> Task<Void, Never>? {
        pendingLeaveOut = nil
        guard canManageMembers, changingMember == nil else { return nil }
        // An earlier try's notice says nothing about this one.
        if failure == .member || failure == .memberRefused { failure = nil }
        changingMember = choice.username
        let captured = generation
        return Task { await sendLeaveOut(choice, generation: captured) }
    }

    private func sendLeaveOut(_ choice: AlarmLeaveOut, generation captured: Int) async {
        defer { if captured == generation { changingMember = nil } }
        guard isLive(captured), canManageMembers else { return }
        let before = status
        do {
            let isArmed = try await api.leaveAlarmMemberOut(choice, at: target)
            guard isLive(captured) else { return }
            // Shown at once, as after a mode change: the read below can fail. Whatever changed the state meanwhile
            // has a newer answer.
            if status?.mode == before?.mode, status?.effectiveArmed == before?.effectiveArmed {
                status?.effectiveArmed = isArmed
                status?.autoIdleReason = nil
            }
        } catch {
            guard isLive(captured), !(error is CancellationError) else { return }
            switch error as? AlarmAPIError {
            case .conflict, .notFound:
                break // Counted again or gone meanwhile: the current list says so.
            case .unauthorized, .forbidden, .rateLimited, .rejected:
                return handle(error, as: .member) // Nothing was saved.
            default:
                handle(error, as: .member) // hestia may have saved it although its answer was lost.
            }
        }
        await reload()
        // Saved after all, or not needed any more: "Try again" would do nothing, or the opposite.
        if isLive(captured), failure == .member, !isOffered(choice) { failure = nil }
    }

    /// The member was counted again meanwhile, or the mode isn't Auto any more: there is nothing left to ask.
    private func dropOutdatedQuestion() {
        if let choice = pendingLeaveOut, !isOffered(choice) { pendingLeaveOut = nil }
    }

    /// The list on the screen has a button for this very choice.
    private func isOffered(_ choice: AlarmLeaveOut) -> Bool {
        status?.uncountedInAuto.contains { leaveOutChoice(for: $0) == choice } == true
    }

    // MARK: - Acknowledge

    func acknowledge(_ event: AlarmEventRecordWire) async {
        guard canControl, event.canAcknowledge, !isAcknowledgingAll, !acknowledging.contains(event.id) else { return }
        let captured = generation
        acknowledging.insert(event.id)
        defer { if captured == generation { acknowledging.remove(event.id) } }
        do {
            let updated = try await api.acknowledgeAlarmEvent(id: event.id, at: target)
            guard isLive(captured) else { return }
            let wasLoading = isLoading
            invalidateReads()
            replace(updated)
            if failure != .modeRefused, failure != .forbidden { failure = nil }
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

    /// Capture the newest visible fire, including one already acknowledged, in hestia's ordering.
    func requestAcknowledgeAll() {
        guard canAcknowledgeAll, canStartAckAll, pendingAckAll == nil, let boundary = ackAllBoundary else { return }
        pendingAckAll = AckAllConfirmation(boundaryID: boundary.id, access: controlGeneration(),
                                          feature: ackAllFeatureRevision)
    }

    func cancelAcknowledgeAll() {
        pendingAckAll = nil
    }

    func memberContractDidChange() {
        if supportsMemberContract() { ackAll.isUnsupported = false }
        invalidateEventContract()
        let revision = loadRevision
        let captured = generation
        // The new contract can reload from page one while an old cursor request is still in flight.
        Task { [weak self] in
            guard let self, isLive(captured), revision == loadRevision else { return }
            await reload()
        }
    }

    private func invalidateEventContract() {
        ackAllFeatureRevision += 1
        cancelAcknowledgeAll()
        nextCursor = nil
        exhaustedCursor = nil
        invalidateReads()
    }

    @discardableResult
    func confirmAcknowledgeAll(_ presented: AckAllConfirmation? = nil) -> Task<Void, Never>? {
        let confirmation = presented ?? pendingAckAll
        cancelAcknowledgeAll()
        guard let confirmation, canControl, supportsAckAll, canStartAckAll,
              confirmation.access == controlGeneration(), confirmation.feature == ackAllFeatureRevision else { return nil }
        let captured = generation
        ackAll.isInFlight = true
        ackAllNotice = nil
        return Task { await sendAckAll(confirmation, generation: captured) }
    }

    private func sendAckAll(_ confirmation: AckAllConfirmation, generation captured: Int) async {
        let access = confirmation.access
        let feature = confirmation.feature
        defer { ackAll.isInFlight = false }
        guard isLive(captured), canControl, access == controlGeneration(), feature == ackAllFeatureRevision else { return }
        do {
            _ = try await api.acknowledgeAllAlarmEvents(through: confirmation.boundaryID, at: target)
            // hestia acknowledged everything this boundary covers, and no later fire becomes eligible for it.
            ackAll.settledBoundaryID = confirmation.boundaryID
            guard access == controlGeneration(), feature == ackAllFeatureRevision else { return }
            guard isLive(captured), canControl else {
                if isCleared { onAckAllAfterClose() }
                return
            }
            invalidateReads()
            await reload()
        } catch {
            guard isLive(captured), canControl, access == controlGeneration(),
                  feature == ackAllFeatureRevision, !(error is CancellationError) else { return }
            switch error as? AlarmAPIError {
            case .ackAllUnsupported:
                ackAll.isUnsupported = true
                invalidateEventContract()
                resetRequested = true
                await reload()
            case .unauthorized:
                onUnauthorized()
            case .forbidden:
                ackAllNotice = .refused
                onForbidden()
            case .notFound, .conflict:
                ackAllNotice = .listChanged
                resetRequested = true
                await reload()
            case .rateLimited(let retryAfter):
                let seconds = retryAfter.map { max(1, Int($0.rounded(.up))) }
                ackAllNotice = .rateLimited(seconds: seconds)
                if let seconds { ackAll.delayRetry(for: .seconds(seconds), sleep: sleep) }
            default:
                ackAllNotice = .failed
            }
        }
    }

    /// A read that started before a write finished may hold the state from before it: discard its result.
    private func invalidateReads() {
        loadRevision += 1
        finishLoading()
    }

    private func replace(_ event: AlarmEventRecordWire) {
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            events[index] = event.keepingFireAt(of: events[index])
        }
        if let status, status.lastEvent?.id == event.id {
            self.status = AlarmStatusWire(
                mode: status.mode, modeSetBy: status.modeSetBy, modeSetAt: status.modeSetAt,
                effectiveArmed: status.effectiveArmed, household: status.household,
                members: status.members, lastEvent: event, autoIdleReason: status.autoIdleReason,
                uncountedMembers: status.uncountedMembers
            )
        }
    }

    // MARK: - Lifecycle

    /// The screen closed or the session changed: nothing loads or changes any more.
    func clear() {
        generation += 1
        isCleared = true
        refreshAgain = false
        finishLoading()
        isLoadingMore = false
        changingMode = nil
        acknowledging = []
        pendingConfirmation = nil
        changingMember = nil
        cancelLeaveOut()
        cancelAcknowledgeAll()
    }

    private func isLive(_ captured: Int) -> Bool {
        captured == generation && !isCleared && isCurrent()
    }

    private func hideRefusedData() {
        refusal.record()
        failure = .forbidden
        status = nil
        events = []
        nextCursor = nil
        devices?.cancelRemoval()
        cancelAcknowledgeAll()
        invalidateReads()
        // Asked for while the refused read ran. It is one more read, not a loop: only a new trigger asks again.
        startQueuedRefresh()
    }

    /// A permission check sent after the last refusal still grants the alarm: what was hidden may be read again.
    func accessConfirmed() {
        guard isRefused, !isCleared else { return }
        refusal.isAccessConfirmed = true
        guard !refusal.didRetryRead else { return }
        refusal.didRetryRead = true
        liveEventReceived()
    }

    private func handle(_ error: any Error, as kind: Failure) {
        if error is CancellationError { return }
        ackAllNotice = nil
        switch error as? AlarmAPIError {
        case .unauthorized:
            onUnauthorized()
        case .forbidden:
            // The screen stays open and says so; the rechecked grants decide whether it closes and what it offers.
            switch kind {
            case .mode: failure = .modeRefused
            case .acknowledge: failure = .acknowledgeRefused
            case .member: failure = .memberRefused
            default: hideRefusedData()
            }
            pendingConfirmation = nil
            cancelLeaveOut()
            onForbidden()
        case .unavailable:
            // Without the route for members the rest of the alarm still works.
            failure = kind == .member ? .member : .unavailable
        case .rateLimited:
            failure = .rateLimited
        default:
            failure = kind
        }
    }
}

/// The reservation, rate limit, and remembered missing route are shared across alarm screens in a session.
@MainActor
@Observable
final class AlarmAckAllState {
    var isInFlight = false
    var isUnsupported = false
    /// The last boundary for which hestia had nothing left to acknowledge.
    var settledBoundaryID: String?
    private var retryUntil: ContinuousClock.Instant?
    var isWaitingToRetry: Bool { retryUntil.map { ContinuousClock.now < $0 } ?? false }

    func delayRetry(for duration: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        let deadline = ContinuousClock.now + duration
        retryUntil = deadline
        Task { [weak self] in
            try? await sleep(duration)
            guard let self, retryUntil == deadline else { return }
            retryUntil = nil
        }
    }
}

/// hestia's refusal of an alarm read. One lives as long as the session, so it outlasts a closed alarm screen.
@MainActor
@Observable
final class AlarmReadRefusal {
    var isRefused = false
    /// The grants were confirmed after the last refusal.
    @ObservationIgnored var isAccessConfirmed = false
    /// The one automatic read after a refusal was sent, so a lasting refusal cannot loop.
    @ObservationIgnored var didRetryRead = false

    func record() {
        if !isRefused { didRetryRead = false }
        isRefused = true
        isAccessConfirmed = false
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
        case .forbidden: APIError.forbidden.message
        case .member: "Couldn’t save the change. Try again."
        case .modeRefused, .acknowledgeRefused, .memberRefused: "The server refused the change."
        }
    }
}

extension AlarmStore.AckAllNotice {
    var message: LocalizedStringResource {
        switch self {
        case .listChanged: "The event list changed. Check the current events."
        case .failed: "Couldn’t acknowledge all events. Try again."
        case .refused: "The server refused the change."
        case .rateLimited(let seconds?):
            "Too many requests. Try again in \(seconds) seconds."
        case .rateLimited(nil): "Too many changes. Wait a moment and try again."
        }
    }
}
