import Foundation
import Observation
import UIKit

/// Schedules the periodic presence refresh so hestia's 24 h staleness never marks an enrolled iPhone unknown.
@MainActor
protocol PresenceRefreshScheduling: AnyObject {
    /// Schedules the next background refresh. `retryInterval` is non-nil only while a report can be
    /// retried in the background; nil uses the normal periodic interval.
    func schedule(retryInterval: TimeInterval?)
    func cancel()
}

/// Reports home or away for the away alarm (hestia #436). The home point and every
/// coordinate stay on this iPhone; only the state from the device-only geofence is sent.
///
/// Reports are single-flight and newest-wins: a state superseded while a send or a
/// retry wait is pending is never sent. Stopping bumps the generation, so a response
/// or a retry that resumes afterwards cannot report or change state.
@MainActor
@Observable
final class PresenceReporter {
    enum Notice: Equatable {
        case locationDenied, needsAlways, locationFailed, monitoringFailed, optOutFailed, saveFailed
    }

    nonisolated static let maxRetryAttempts = 3
    nonisolated static let maxReportRetryAttempts = HTTPSession.presenceReportTimeouts.count - 1
    nonisolated static let drainBudget: Duration = .seconds(27)
    nonisolated static let pendingRefreshIntervals: [TimeInterval] = [5 * 60, 15 * 60, 30 * 60, 60 * 60]
    nonisolated static let backgroundPolls = 25

    private(set) var isEnabled: Bool
    private(set) var hasHome: Bool
    private(set) var authorization: PresenceLocationAuthorization
    private(set) var notice: Notice?
    private(set) var isSettingHome = false
    /// hestia refused this device's report (401/403): the token must be paired again with presence.
    private(set) var reportingRefused = false
    /// The credential hestia refused. Nothing more is sent with it until the app starts or comes to the foreground.
    @ObservationIgnored private var refusedTarget: PresenceReportTarget?
    @ObservationIgnored private(set) var isPaused = false
    /// The enrollment a manager removed. Nothing is reported for it until a new one replaces it.
    private(set) var withdrawal: PresenceWithdrawal?
    /// The last state hestia accepted in this launch.
    private(set) var lastReported: ReportedPresence?

    @ObservationIgnored private let api: (any PresenceReportingAPI)?
    @ObservationIgnored private let location: any PresenceLocationProviding
    @ObservationIgnored private let store: any PresenceHomeStoring
    @ObservationIgnored private let scheduler: (any PresenceRefreshScheduling)?
    @ObservationIgnored private let backgroundTasks: (any PresenceBackgroundTaskRunning)?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    /// The origin and credential a report may use now, or nil when none may be sent.
    @ObservationIgnored var target: @MainActor () -> PresenceReportTarget? = { nil }
    /// False once this session's capabilities are known to lack `presence.report`.
    @ObservationIgnored var isAllowed: @MainActor () -> Bool = { false }
    /// hestia answered a report that the device token has ended, and the app is in the foreground. In the background
    /// iOS could cut a pairing off and leave an enrollment that never reports.
    @ObservationIgnored var onExpired: @MainActor (PresenceReportTarget) -> Void = { _ in }
    @ObservationIgnored var onInvalid: @MainActor (PresenceReportTarget) -> Void = { _ in }
    @ObservationIgnored var onTokenAccepted: @MainActor (PresenceReportTarget) -> Void = { _ in }

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var desired: (state: ReportedPresence, revision: Int)?
    @ObservationIgnored private var drainID: UUID?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var drainDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var backgroundAssertion = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var backgroundAssertionToken: UUID?
    @ObservationIgnored private var retryPause: Task<Void, Error>?
    @ObservationIgnored private var retryAfterPause: Task<Void, Error>?
    @ObservationIgnored private var retryAfter: (target: PresenceReportTarget, until: ContinuousClock.Instant)?
    @ObservationIgnored private var applicationState: UIApplication.State = .inactive
    private var isInForeground: Bool { applicationState == .active }
    @ObservationIgnored private var foregroundRetry: (task: Task<Void, Never>, target: PresenceReportTarget)?
    @ObservationIgnored private var foregroundRetryAttempt = 0
    private struct BackgroundRefreshRun {
        var attempted: (state: ReportedPresence, revision: Int)?
    }
    @ObservationIgnored private var backgroundRefreshRun: BackgroundRefreshRun?
    /// Consecutive background wakes that did not deliver the same retryable pending place.
    @ObservationIgnored private var failedBackgroundWakes = 0
    @ObservationIgnored private var awaitingState = false
    @ObservationIgnored private var awaitingForegroundState = false
    @ObservationIgnored private var stateAssertion: (id: UIBackgroundTaskIdentifier, token: UUID)?
    @ObservationIgnored private var requestedAlways = false
    /// Consecutive failed registrations of the home region.
    @ObservationIgnored private var monitoringFailures = 0
    /// A delayed registration retry is waiting, so a background wake stays until it has run.
    @ObservationIgnored private var monitoringRetryPending = false
    /// Called whenever the home region may be monitored: opted in, home set, location always allowed.
    @ObservationIgnored var onReady: @MainActor () -> Void = {}
    /// The device-only store was unreadable at launch (locked before the first unlock).
    @ObservationIgnored private var awaitingStore = false
    /// An opt-in was withdrawn but could not be removed from the store.
    @ObservationIgnored private var withdrawn = false
    /// Paired again after Unpair, while the stored mark may still wait to be removed.
    @ObservationIgnored private var isPairedAgain = false
    /// The signed-in account, kept to reconcile a record that becomes readable later.
    @ObservationIgnored private var currentAccount: PresenceBinding?

    init(api: (any PresenceReportingAPI)?,
         location: any PresenceLocationProviding,
         store: any PresenceHomeStoring,
         scheduler: (any PresenceRefreshScheduling)? = nil,
         backgroundTasks: (any PresenceBackgroundTaskRunning)? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.api = api
        self.location = location
        self.store = store
        self.scheduler = scheduler
        self.backgroundTasks = backgroundTasks
        self.sleep = sleep
        self.now = now
        isEnabled = false
        hasHome = false
        authorization = location.authorization
        location.onEvent = { [weak self] event in self?.handle(event) }
        loadFromStore()
    }

    /// Restores the persisted intent and home point. While the device-only store is
    /// unreadable (before the first unlock since boot) nothing is cleared; a later refresh loads it.
    private func loadFromStore() {
        guard store.isAvailable else {
            awaitingStore = true
            return
        }
        awaitingStore = false
        withdrawal = store.loadWithdrawal() ?? withdrawal
        if let currentAccount { store.resolveLegacy(for: currentAccount) }
        isEnabled = store.isEnabled && !withdrawn
        if let currentAccount { reconcile(currentAccount) }
        hasHome = isEnabled && store.loadHome() != nil
        if isMonitoringReady {
            startMonitoringIfReady()
        } else if !isEnabled, store.legacyAccount == nil {
            // Nothing stays monitored or scheduled from an earlier opt-in that has since been turned off.
            location.stopMonitoring()
            scheduler?.cancel()
            store.clearHome()
        }
    }

    /// False while the stored intent is unknown, so nothing may act on it being off.
    func isIntentKnown() -> Bool { reloadIfNeeded() && store.legacyAccount == nil }

    /// Loads the store once it became readable. True when it is usable now.
    @discardableResult
    private func reloadIfNeeded() -> Bool {
        guard awaitingStore else { return true }
        store.reload()
        guard store.isAvailable else { return false }
        loadFromStore()
        return true
    }

    /// The account a report may use before this launch has read the session record, or nil when not opted in.
    var binding: PresenceBinding? {
        guard isEnabled, let binding = store.binding, store.account == binding.accountDigest else { return nil }
        return binding
    }

    /// The newest place hestia has not accepted yet. Kept in memory only: a relaunch asks iOS for the current one.
    var unsentState: ReportedPresence? { desired?.state }

    /// Opted in, a home point is set, and iOS lets the region wake Vesta.
    var isMonitoringReady: Bool { isEnabled && hasHome && authorization == .always }

    /// Unpair keeps the home point for the next pairing, but an unpaired iPhone doesn't watch it.
    var isUnpaired: Bool { store.record.isUnpaired == true && !isPairedAgain }
    private var isWatching: Bool { isMonitoringReady && !isUnpaired }
    private var isReportingAllowed: Bool {
        isEnabled && !isPaused && !withdrawn && pendingWithdrawal == nil && !isUnpaired && isAllowed()
    }

    /// hestia ended this iPhone's enrollment while the opt-in stayed on. Only the user may enroll it again,
    /// by pairing or by opting in anew.
    var isRemoved: Bool {
        store.record.isRemoved == true || withdrawal.map { $0.account == store.account } == true
    }

    private func setRemoved(_ removed: Bool) {
        guard (store.record.isRemoved == true) != removed else { return }
        store.update { $0.isRemoved = removed ? true : nil }
    }

    func markRemoved() {
        setRemoved(true)
    }

    // MARK: - Settings

    func setEnabled(_ enabled: Bool, for binding: PresenceBinding? = nil) {
        guard enabled else {
            let wasEnabled = isEnabled
            if !stop(clearingOptIn: true), wasEnabled {
                // Nothing is monitored now, but the stored opt-in would return after a relaunch: not turned off.
                isEnabled = true
                notice = .optOutFailed
            }
            return
        }
        // An opt-in that cannot be stored stays off.
        guard reloadIfNeeded(), !isEnabled else { return }
        let pending = store.record.pendingWithdrawal
        let consent = PresenceDeviceRecord(isEnabled: true, account: binding?.accountDigest, binding: binding,
                                           consentID: UUID(),
                                           reenrollAfterWithdrawal: pending?.binding == binding ? pending?.id : nil)
        guard store.update({ $0 = consent }) else { return }
        withdrawn = false
        isEnabled = true
        reportingRefused = false
        refusedTarget = nil
        notice = nil
        requestedAlways = false
        requestPermission()
    }

    var pendingWithdrawal: PendingPresenceWithdrawal? {
        !withdrawn && reloadIfNeeded() ? store.record.pendingWithdrawal : nil
    }

    var reenrollAfterWithdrawal: UUID? { withdrawn ? nil : store.record.reenrollAfterWithdrawal }

    func finishReenrollment(_ id: UUID) {
        guard reenrollAfterWithdrawal == id else { return }
        store.update { $0.reenrollAfterWithdrawal = nil }
    }

    /// False when the withdrawal could not be saved and the caller should use legacy unenrollment.
    @discardableResult
    func beginWithdrawal(for binding: PresenceBinding) -> Bool {
        let isReadable = reloadIfNeeded()
        if isReadable, !withdrawn, store.record.pendingWithdrawal != nil { return true }
        let pending = PendingPresenceWithdrawal(id: UUID(), binding: binding)
        guard isReadable, store.update({ $0 = PresenceDeviceRecord(pendingWithdrawal: pending) }) else {
            if !stop(clearingOptIn: true) { notice = .optOutFailed }
            return false
        }
        withdrawn = false
        isEnabled = false
        stopMonitoring(keepingHome: false)
        return true
    }

    @discardableResult
    func updateWithdrawal(_ pending: PendingPresenceWithdrawal?) -> Bool {
        store.update { $0.pendingWithdrawal = pending }
    }

    /// Saves the current fix as home. The coordinates are stored on this iPhone only.
    /// True when this call saved it.
    @discardableResult
    func setHomeHere() async -> Bool {
        guard isEnabled, !isSettingHome else { return false }
        guard authorization == .whenInUse || authorization == .always else {
            requestPermission()
            return false
        }
        isSettingHome = true
        let captured = generation
        defer { if captured == generation { isSettingHome = false } }
        do {
            let home = try await location.currentLocation()
            guard captured == generation, isEnabled, home.isValid else { return false }
            do {
                try store.saveHome(home)
            } catch {
                guard captured == generation else { return false }
                notice = .saveFailed
                return false
            }
            hasHome = true
            notice = nil
            // A place recorded for the previous home must not be sent for the new one.
            revision += 1
            dropPending()
            startMonitoringIfReady()
            return true
        } catch {
            guard captured == generation else { return false }
            notice = .locationFailed
            return false
        }
    }

    /// Ties the intent, home point, and pending place to one (origin, actor). Another account or server
    /// never inherits them: a mismatch stops and clears everything. A record that is unreadable now is
    /// reconciled before it can enable anything.
    func bind(_ binding: PresenceBinding?) {
        guard let binding else { return }
        currentAccount = binding
        if awaitingStore {
            reloadIfNeeded()
        } else if store.legacyAccount != nil {
            loadFromStore()
        } else {
            reconcile(binding)
        }
    }

    private func reconcile(_ binding: PresenceBinding) {
        guard isEnabled, !withdrawn else {
            if let pending = pendingWithdrawal, pending.binding != binding {
                stop(clearingOptIn: true)
                return
            }
            // Retries an opt-out whose write failed.
            if store.isEnabled || withdrawn, store.clearConsent() {
                withdrawn = false
                isEnabled = false
            }
            return
        }
        let key = binding.accountDigest
        if let bound = store.account, bound != key {
            stop(clearingOptIn: true)
            return
        }
        store.update {
            $0.account = key
            $0.binding = binding
        }
    }

    /// The opt-in of exactly this account.
    func isEnabled(for binding: PresenceBinding?) -> Bool {
        guard isEnabled, let binding else { return false }
        return store.account == binding.accountDigest
    }

    /// Call before a sign-out or a switch to another account than `next` commits: durably removes the
    /// binding, so a process exit right after the commit cannot report to the old account. Throws when that
    /// is not certain and `required`, and the session must not change then. Returns the removed binding, to bind again if
    /// the session did not change after all.
    func suspendBinding(unless next: PresenceBinding? = nil, required: Bool) throws -> PresenceBinding? {
        let isReadable = reloadIfNeeded()
        if isReadable, store.binding == nil || store.binding == next { return nil }
        let bound = store.binding
        guard isReadable, store.update({ $0.binding = nil }) else {
            guard required else { return nil }
            throw DevicePairingError.storage
        }
        return bound
    }

    /// This account's opt-in, with its binding removed for a session change that has not committed.
    func isSuspended(for binding: PresenceBinding) -> Bool {
        isEnabled(for: binding) && store.binding == nil
    }

    /// No session was restored. An opt-in without its binding is a sign-out that was interrupted.
    func finishInterruptedSignOut() {
        if isEnabled, binding == nil { stop(clearingOptIn: true) }
    }

    // MARK: - Lifecycle

    /// Ask iOS whether this iPhone is inside the home region and report the answer.
    /// A recovery sample can take priority over a place recorded before reconnecting.
    func refresh(preferringCurrentState: Bool = false) {
        reloadIfNeeded()
        settleUnpaired()
        if !preferringCurrentState { deliverPending() }
        guard isWatching, isReportingAllowed, reenrollAfterWithdrawal == nil else {
            finishStateRequest()
            if preferringCurrentState { deliverPending() }
            return
        }
        registerHomeIfNeeded()
        guard location.monitoredHome != nil else {
            finishStateRequest()
            if preferringCurrentState { deliverPending() }
            return
        }
        awaitingState = true
        if preferringCurrentState { awaitingForegroundState = true }
        location.requestState()
        protectStateRequest()
    }

    func enterForeground(refreshLocation: Bool = false) {
        applicationState = .active
        endStateAssertion()
        allowRefusedRetry()
        cancelForegroundRetry()
        // A local retry pause can be replaced by a fresh drain. A POST or a server pause stays in flight.
        if retryPause != nil {
            cancelDrain()
            backgroundRefreshRun?.attempted = nil
        }
        if refreshLocation { refresh(preferringCurrentState: true) } else { deliverPending() }
    }

    func enterBackground() {
        applicationState = .background
        cancelForegroundRetry()
        protectStateRequest()
        // A drain that started without an assertion in the foreground needs one now.
        if let id = drainID, backgroundAssertion == .invalid, !takeBackgroundAssertion(for: id) {
            cancelDrain()
        }
        if hasRetryablePendingReport { scheduleRefresh() }
    }

    private func protectStateRequest() {
        guard awaitingState, backgroundRefreshRun == nil, stateAssertion == nil, let backgroundTasks,
              applicationState == .background || (applicationState == .inactive && backgroundTasks.isInBackground)
        else { return }
        let token = UUID()
        stateAssertion = (.invalid, token)
        let id = backgroundTasks.beginBackgroundTask { [weak self] in
            guard let self, stateAssertion?.token == token else { return }
            finishStateRequest()
        }
        guard stateAssertion?.token == token else {
            if id != .invalid { backgroundTasks.endBackgroundTask(id) }
            return
        }
        if id == .invalid { finishStateRequest() } else { stateAssertion = (id, token) }
    }

    private func endStateAssertion() {
        let assertion = stateAssertion
        stateAssertion = nil
        if let assertion, assertion.id != .invalid { backgroundTasks?.endBackgroundTask(assertion.id) }
    }

    private func finishStateRequest() {
        awaitingState = false
        awaitingForegroundState = false
        endStateAssertion()
    }

    /// A refused credential gets another try in the foreground. The refusal stays shown until a report is accepted.
    func allowRefusedRetry() {
        refusedTarget = nil
        failedBackgroundWakes = 0
    }

    /// Sends a place recorded while access or the credential was not yet usable, as soon as it is.
    /// Called whenever authorization resolves, independent of any screen.
    func deliverPending() {
        reloadIfNeeded()
        if isEnabled, desired != nil {
            startDrain()
            if isWatching || hasRetryablePendingReport { scheduleRefresh() }
        }
    }

    /// The periodic refresh. Waits a bounded time for the state and the report, then reschedules.
    @discardableResult
    func backgroundRefresh() async -> Bool {
        guard backgroundRefreshRun == nil else { return false }
        reloadIfNeeded()
        settleUnpaired()
        guard isEnabled, isWatching || hasRetryablePendingReport else { return true }
        scheduleRefresh()
        guard !Task.isCancelled else { return false }
        let captured = generation
        let startingRevision = desired?.revision
        backgroundRefreshRun = BackgroundRefreshRun(attempted: drainTask == nil ? nil : desired)
        defer {
            if captured == generation {
                backgroundRefreshRun = nil
                scheduleForegroundRetry()
            }
        }
        refresh()
        let completedWait = await waitForBackgroundRefresh(captured: captured)
        guard captured == generation else { return true }
        guard completedWait else {
            recordFailedBackgroundWake(startingRevision: startingRevision)
            return false
        }
        return finishBackgroundRefresh(startingRevision: startingRevision)
    }

    private func waitForBackgroundRefresh(captured: Int) async -> Bool {
        for _ in 0..<Self.backgroundPolls {
            guard captured == generation else { return true }
            guard isBackgroundRefreshActive else { return true }
            do { try await sleep(.seconds(1)) } catch { return false }
            guard !Task.isCancelled else { return false }
        }
        return true
    }

    private var isBackgroundRefreshActive: Bool {
        awaitingState || drainTask != nil || monitoringRetryPending
    }

    private func finishBackgroundRefresh(startingRevision: Int?) -> Bool {
        let succeeded = !isBackgroundRefreshActive && !hasRetryablePendingReport
        if !succeeded {
            recordFailedBackgroundWake(startingRevision: startingRevision)
        }
        return succeeded
    }

    private func recordFailedBackgroundWake(startingRevision: Int?) {
        guard hasRetryablePendingReport, desired?.revision == startingRevision else { return }
        if failedBackgroundWakes < Self.pendingRefreshIntervals.count - 1 {
            failedBackgroundWakes += 1
        }
        scheduleRefresh()
    }

    /// Disable, unpair, logout, or a removed grant: stop monitoring and send nothing more.
    /// `clearingOptIn` is false for Unpair: the opt-in and home point stay, so pairing again enrolls this iPhone.
    /// Everything else deletes the home point.
    /// False when the stored opt-in could not be removed. For Unpair also when the stored intent can't be read, or the
    /// unpair can't be recorded: a relaunch would then watch the home of an unpaired iPhone, so nothing changes and the
    /// unpair must not go on.
    @discardableResult
    func stop(clearingOptIn: Bool) -> Bool {
        guard clearingOptIn || isIntentKnown() else { return false }
        let keepsHome = !clearingOptIn && isEnabled
        if keepsHome, !store.update({
            $0.isUnpaired = true
            $0.enrollmentPending = nil
        }) { return false }
        stopMonitoring(keepingHome: keepsHome)
        guard clearingOptIn else { return true }
        isEnabled = false
        withdrawn = !store.clearConsent()
        return !withdrawn
    }

    private func stopMonitoring(keepingHome: Bool) {
        generation += 1
        revision += 1
        dropPending()
        cancelDrain()
        retryAfter = nil
        backgroundRefreshRun = nil
        finishStateRequest()
        isSettingHome = false
        monitoringFailures = 0
        monitoringRetryPending = false
        location.stopMonitoring()
        scheduler?.cancel()
        isPairedAgain = false
        isPaused = false
        if !keepingHome {
            store.clearHome()
            hasHome = false
        }
        notice = nil
        reportingRefused = false
        refusedTarget = nil
    }

    /// The grant is unknown, so crossings are not recorded for now. A place not sent by now may be wrong when reporting
    /// resumes, and a wrong one could arm the alarm with someone at home: only a fresh sample may answer then.
    func pauseReporting() {
        isPaused = true
        // The next sample counts as new, even if a background refresh already tried to send the same place.
        revision += 1
        cancelDrain()
        dropPending()
        finishStateRequest()
        retryAfter = nil
    }

    func resumeReporting() {
        guard isPaused else { return }
        isPaused = false
        if isWatching, let home = store.loadHome() {
            // Rotate the monitored region identifier so a delayed pre-pause
            // didDetermineState callback from CoreLocation cannot reach report() after resume.
            location.startMonitoring(home: home, radius: AlarmPresenceContract.homeRadius)
        } else {
            // If Always access (or home) was lost while paused, still invalidate the old region
            // identifier so a delayed pre-pause callback cannot reach report() after resume.
            location.stopMonitoring()
        }
        refresh()
    }

    /// A manager removed this iPhone's enrollment, so hestia withdrew `presence.report` from its token.
    /// It is kept across launches; a report still in flight cannot clear it.
    func recordWithdrawal(of deviceID: String, for binding: PresenceBinding) {
        cancelDrain()
        dropPending()
        retryAfter = nil
        let removed = PresenceWithdrawal(account: binding.accountDigest, deviceID: deviceID)
        withdrawal = removed
        store.saveWithdrawal(removed)
        if store.account == removed.account { setRemoved(true) }
        if isWatching { scheduleRefresh() }
    }

    func isWithdrawn(_ deviceID: String, for binding: PresenceBinding) -> Bool {
        guard let withdrawal, withdrawal.deviceID == deviceID else { return false }
        return withdrawal.account == binding.accountDigest
    }

    /// A pairing installed this device's token: another device, or the same one enrolled again.
    func tokenInstalled(_ deviceID: String, enrolledAgain: Bool) {
        // A refusal or rate limit of the previous bearer says nothing about this one.
        reportingRefused = false
        refusedTarget = nil
        retryAfter = nil
        retryAfterPause?.cancel()
        cancelForegroundRetry()
        failedBackgroundWakes = 0
        // Version 2.2.2 stored a removal only as a withdrawal, and that one goes away with the old token.
        if enrolledAgain { setRemoved(false) } else if isRemoved { setRemoved(true) }
        guard let withdrawal, enrolledAgain || withdrawal.deviceID != deviceID else { return }
        self.withdrawal = nil
        store.saveWithdrawal(nil)
    }

    /// Settles an unpair against the token this iPhone holds now. One that reports means it was paired again,
    /// or the unpair didn't finish: watch again, with a place from iOS and none recorded before.
    /// Otherwise nothing is watched. Removing the stored mark is tried again on every refresh.
    func settleUnpaired() {
        guard isEnabled, store.record.isUnpaired == true else { return }
        if isPairedAgain {
            store.update { $0.isUnpaired = nil }
        } else if target() != nil {
            isPairedAgain = true
            store.update { $0.isUnpaired = nil }
            startMonitoringIfReady()
        } else {
            location.stopMonitoring()
            scheduler?.cancel()
        }
    }

    /// Restores watching after a failed unpair whose credential never left this iPhone.
    func restoreAfterFailedUnpair(wasPaused: Bool) {
        guard isEnabled, store.record.isUnpaired == true else { return }
        isPairedAgain = true
        store.update { $0.isUnpaired = nil }
        isPaused = wasPaused
        startMonitoringIfReady()
    }

    // MARK: - Location events

    func handle(_ event: PresenceLocationEvent) {
        switch event {
        case .authorizationChanged(let status):
            authorization = status
            guard isEnabled else { return }
            // Without Always, iOS stops reporting crossings: a place not sent by now may be stale when access
            // comes back, so the fresh state answers instead.
            if status != .always {
                finishStateRequest()
                dropPending()
            }
            switch status {
            case .whenInUse:
                notice = .needsAlways
                if !requestedAlways {
                    requestedAlways = true
                    location.requestAlways()
                }
            case .denied: notice = .locationDenied
            case .always:
                if notice == .needsAlways || notice == .locationDenied { notice = nil }
                startMonitoringIfReady()
            case .notDetermined: break
            }
        case .entered:
            reloadIfNeeded()
            awaitingForegroundState = false
            report(.home)
        case .exited:
            reloadIfNeeded()
            awaitingForegroundState = false
            report(.away)
        case .determined(let state):
            let shouldDeliverPending = awaitingForegroundState
            awaitingForegroundState = false
            // Take the POST's assertion before releasing the one that protects the sample.
            defer { finishStateRequest() }
            monitoringFailures = 0
            if notice == .monitoringFailed { notice = nil }
            if let state { report(state) } else if shouldDeliverPending { deliverPending() }
        case .monitoringFailed:
            let shouldDeliverPending = awaitingForegroundState
            finishStateRequest()
            if isEnabled { notice = .monitoringFailed }
            retryMonitoring()
            if shouldDeliverPending { deliverPending() }
        }
    }

    private func requestPermission() {
        switch authorization {
        case .notDetermined: location.requestWhenInUse()
        case .whenInUse:
            notice = .needsAlways
            requestedAlways = true
            location.requestAlways()
        case .denied: notice = .locationDenied
        case .always: startMonitoringIfReady()
        }
    }

    private func startMonitoringIfReady() {
        guard isMonitoringReady, store.loadHome() != nil else { return }
        if isWatching {
            registerHomeIfNeeded()
            scheduleRefresh()
            refresh()
        }
        onReady()
    }

    /// See `PresenceDeviceRecord.enrollmentPending`.
    var isEnrollmentPending: Bool { store.record.enrollmentPending == true }

    func setEnrollmentPending(_ pending: Bool) {
        guard isEnrollmentPending != pending else { return }
        store.update { $0.enrollmentPending = pending ? true : nil }
    }

    /// Registers only when the home point or the monitoring state changed, not on every publish.
    private func registerHomeIfNeeded() {
        guard let home = store.loadHome(), location.monitoredHome != home else { return }
        location.startMonitoring(home: home, radius: AlarmPresenceContract.homeRadius)
    }

    /// A region that failed to register would leave the last place standing, such as away after coming home.
    /// Tries again at once, so a background wake still gets an answer, then with a backoff, and on every refresh.
    private func retryMonitoring() {
        guard isWatching, monitoringFailures < Self.maxRetryAttempts else { return }
        monitoringFailures += 1
        guard monitoringFailures > 1 else { return refresh() }
        let delay = Self.backoff(monitoringFailures - 1)
        let captured = generation
        monitoringRetryPending = true
        Task { [weak self] in
            guard let self else { return }
            defer { if captured == generation { monitoringRetryPending = false } }
            do { try await sleep(.seconds(delay)) } catch { return }
            guard captured == generation else { return }
            refresh()
        }
    }

    // MARK: - Reporting

    /// Whether a pending report can actually be sent in the background now.
    /// Missing credentials, a refused credential, or disallowed capabilities can only be resolved in the foreground.
    private var hasRetryablePendingReport: Bool {
        desired != nil && usableTarget != nil
    }

    private var usableTarget: PresenceReportTarget? {
        guard isReportingAllowed, reenrollAfterWithdrawal == nil, api != nil,
              let current = target(), current != refusedTarget else { return nil }
        return current
    }

    private var pendingRefreshInterval: TimeInterval? {
        guard hasRetryablePendingReport else { return nil }
        let index = min(failedBackgroundWakes, Self.pendingRefreshIntervals.count - 1)
        return Self.pendingRefreshIntervals[index]
    }

    private func report(_ state: ReportedPresence) {
        // Opted in is enough to keep the place: a briefly unknown home or credential must not drop it.
        guard isReportingAllowed else { return }
        // A refresh may have finished its drain before Core Location answered with the same place.
        if let attempted = backgroundRefreshRun?.attempted,
           attempted.state == state, attempted.revision == revision { return }
        let runningDrain = drainTask != nil ? drainID : nil
        if desired?.state != state {
            revision += 1
            desired = (state, revision)
            failedBackgroundWakes = 0
            cancelForegroundRetry()
            retryPause?.cancel()
            if let id = runningDrain, hasRetryablePendingReport {
                backgroundRefreshRun?.attempted = desired
                drainDeadline = now() + Self.drainBudget
                _ = takeBackgroundAssertion(for: id)
            }
        }
        if runningDrain == nil { startDrain() }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        scheduler?.schedule(retryInterval: pendingRefreshInterval)
    }

    private func startDrain() {
        // Keep retry state while the credential is temporarily unreadable.
        guard let current = usableTarget else { return }
        discardRetryAfter(forOtherTargetThan: current)
        if let foregroundRetry, foregroundRetry.target != current { cancelForegroundRetry() }
        guard !awaitingForegroundState, drainTask == nil, foregroundRetry == nil, let desired,
              backgroundRefreshRun?.attempted?.revision != desired.revision else { return }
        let id = UUID()
        drainID = id
        drainDeadline = now() + Self.drainBudget
        // Take the assertion before returning from CoreLocation's callback.
        let hasAssertion = takeBackgroundAssertion(for: id)
        guard drainID == id else { return }
        guard hasAssertion || isInForeground else {
            finishDrain()
            return
        }
        backgroundRefreshRun?.attempted = desired
        let run = DrainRun(id: id, captured: generation)
        drainTask = Task { await drain(run) }
    }

    private func takeBackgroundAssertion(for id: UUID) -> Bool {
        let previous = backgroundAssertion
        let previousToken = backgroundAssertionToken
        let token = UUID()
        backgroundAssertionToken = token
        let next = backgroundTasks?.beginBackgroundTask { [weak self] in
            guard let self, drainID == id, backgroundAssertionToken == token else { return }
            cancelDrain()
        } ?? .invalid
        guard drainID == id, backgroundAssertionToken == token else {
            if next != .invalid { backgroundTasks?.endBackgroundTask(next) }
            return false
        }
        if next == .invalid {
            backgroundAssertion = previous
            backgroundAssertionToken = previousToken
            return previous != .invalid
        }
        backgroundAssertion = next
        if previous != .invalid, previous != next {
            backgroundTasks?.endBackgroundTask(previous)
        }
        return true
    }

    private func finishDrain() {
        drainID = nil
        drainTask = nil
        drainDeadline = nil
        retryPause?.cancel()
        retryPause = nil
        retryAfterPause?.cancel()
        retryAfterPause = nil
        backgroundAssertionToken = nil
        let assertion = backgroundAssertion
        backgroundAssertion = .invalid
        if assertion != .invalid { backgroundTasks?.endBackgroundTask(assertion) }
    }

    private func cancelDrain() {
        drainTask?.cancel()
        finishDrain()
    }

    private struct DrainRun {
        let id: UUID
        let captured: Int
        var revision: Int?
        var target: PresenceReportTarget?
        var attempt = 0

        func nextAttempt(revision: Int, target: PresenceReportTarget) -> Int {
            (self.revision == revision && self.target == target) ? attempt : 0
        }

        mutating func prepareAttempt(revision: Int, target: PresenceReportTarget) -> TimeInterval {
            if self.revision != revision || self.target != target {
                self.revision = revision
                self.target = target
                attempt = 0
            }
            return HTTPSession.presenceReportTimeout(forAttempt: attempt)
        }
    }

    private func drain(_ started: DrainRun) async {
        defer { finishDrainIfCurrent(id: started.id) }
        var run = started
        while isDrainCurrent(run), !awaitingForegroundState, let next = desired {
            // Without a usable credential the newest state waits for the next foreground or refresh.
            guard let api, let target = usableTarget else { return }
            discardRetryAfter(forOtherTargetThan: target)
            if let retryAfter {
                let nextAttempt = run.nextAttempt(revision: next.revision, target: target)
                guard await waitForRetryAfter(retryAfter.until, run: run, nextAttempt: nextAttempt) else { return }
                continue
            }
            let attemptTimeout = run.prepareAttempt(revision: next.revision, target: target)
            guard fitsDrainDeadline(timeout: attemptTimeout, startingAt: now()) else { return }
            backgroundRefreshRun?.attempted = next
            guard await sendReportAttempt(api: api, next: next, target: target, timeout: attemptTimeout, run: &run) else {
                return
            }
        }
    }

    private func finishDrainIfCurrent(id: UUID) {
        guard drainID == id else { return }
        finishDrain()
        scheduleForegroundRetry()
        if isEnabled, isWatching || hasRetryablePendingReport { scheduleRefresh() }
    }

    private func fitsDrainDeadline(timeout: TimeInterval, startingAt: ContinuousClock.Instant) -> Bool {
        guard let drainDeadline else { return false }
        return startingAt + .seconds(timeout) <= drainDeadline
    }

    private func scheduleForegroundRetry() {
        guard isInForeground, !awaitingForegroundState, backgroundRefreshRun == nil, drainTask == nil, foregroundRetry == nil,
              let next = desired, let current = usableTarget else { return }
        discardRetryAfter(forOtherTargetThan: current)
        foregroundRetryAttempt = min(foregroundRetryAttempt + 1, Self.maxRetryAttempts)
        let delay = retryAfter.map { max(.zero, now().duration(to: $0.until)) }
            ?? .seconds(Self.backoff(foregroundRetryAttempt))
        let captured = generation
        let task = Task { [weak self, sleep] in
            // Task cancellation also fences a wait that returns after a new timer replaces it.
            let completed = (try? await sleep(delay)) != nil
            guard let self, !Task.isCancelled, captured == generation, isInForeground,
                  desired?.revision == next.revision else { return }
            foregroundRetry = nil
            guard completed else { return }
            if usableTarget != current { foregroundRetryAttempt = 0 }
            deliverPending()
        }
        foregroundRetry = (task, current)
    }

    private func cancelForegroundRetry() {
        foregroundRetry?.task.cancel()
        foregroundRetry = nil
        foregroundRetryAttempt = 0
    }

    private func discardRetryAfter(forOtherTargetThan current: PresenceReportTarget) {
        guard let retryAfter, retryAfter.target != current else { return }
        self.retryAfter = nil
        retryAfterPause?.cancel()
    }

    private func isDrainCurrent(_ run: DrainRun) -> Bool {
        run.captured == generation && drainID == run.id && !Task.isCancelled
    }

    private func sendReportAttempt(
        api: any PresenceReportingAPI, next: (state: ReportedPresence, revision: Int),
        target: PresenceReportTarget, timeout: TimeInterval, run: inout DrainRun
    ) async -> Bool {
        do {
            _ = try await api.reportPresence(next.state, to: target, timeout: timeout)
            guard isDrainCurrent(run) else { return false }
            if self.target() == target {
                recordAccepted(next)
                onTokenAccepted(target)
            }
            return true
        } catch {
            guard isDrainCurrent(run) else { return false }
            return await handleReportFailure(error, next: next, target: target, run: &run)
        }
    }

    private func recordAccepted(_ sent: (state: ReportedPresence, revision: Int)) {
        reportingRefused = false
        refusedTarget = nil
        failedBackgroundWakes = 0
        setRemoved(false)
        lastReported = sent.state
        if desired?.revision == sent.revision {
            dropPending()
        }
    }

    private func waitForRetryAfter(_ until: ContinuousClock.Instant, run: DrainRun, nextAttempt: Int) async -> Bool {
        let delay = now().duration(to: until)
        if delay > .zero {
            let nextTimeout = HTTPSession.presenceReportTimeout(forAttempt: nextAttempt)
            // A long server pause survives this drain and is checked again on the next wake.
            guard fitsDrainDeadline(timeout: nextTimeout, startingAt: until) else { return false }
            let result = await runDrainPause(delay, storing: { self.retryAfterPause = $0 })
            guard isDrainCurrent(run) else { return false }
            retryAfterPause = nil
            if case .failure = result, retryAfter != nil { return false }
        }
        retryAfter = nil
        return true
    }

    private func handleReportFailure(
        _ error: any Error, next: (state: ReportedPresence, revision: Int),
        target: PresenceReportTarget, run: inout DrainRun
    ) async -> Bool {
        let failure = (error as? PresenceReportFailure) ?? .retryable(delay: nil)
        if [.unauthorized, .invalid, .forbidden, .expired].contains(failure), self.target() == target {
            // Every state would be refused alike. A newer place waits for another credential or try.
            reportingRefused = true
            refusedTarget = target
            if desired?.revision == next.revision { dropPending() }
            if failure == .forbidden { setRemoved(true) }
            if failure == .expired, isInForeground { onExpired(target) }
            if failure == .invalid, isInForeground { onInvalid(target) }
            return false
        }
        // Fence by credential and revision: a failure for an old bearer or a superseded state
        // must not drop a newer place or ask for a new pairing. Try the newest state again.
        let superseded = desired?.revision != next.revision || self.target() != target
        switch failure {
        case .unauthorized, .invalid, .forbidden, .expired, .rejected:
            if superseded { return true }
            dropPending()
            return false
        case .retryable(let serverDelay):
            return await handleRetryableFailure(
                serverDelay: serverDelay, nextRevision: next.revision, target: target, superseded: superseded, run: &run
            )
        }
    }

    private func handleRetryableFailure(
        serverDelay: TimeInterval?, nextRevision: Int, target: PresenceReportTarget,
        superseded: Bool, run: inout DrainRun
    ) async -> Bool {
        let retryDelay = Self.normalizedRetryAfter(serverDelay)
        if let retryDelay, self.target() == target {
            retryAfter = (target, now() + .seconds(retryDelay))
        }
        if superseded { return true }
        run.attempt += 1
        guard run.attempt <= Self.maxReportRetryAttempts else { return false }
        if retryDelay != nil { return true }
        let delay = Duration.seconds(run.attempt)
        let nextTimeout = HTTPSession.presenceReportTimeout(forAttempt: run.attempt)
        guard fitsDrainDeadline(timeout: nextTimeout, startingAt: now() + delay) else { return false }
        let result = await runDrainPause(delay, storing: { self.retryPause = $0 })
        guard isDrainCurrent(run) else { return false }
        retryPause = nil
        if case .failure = result, desired?.revision == nextRevision { return false }
        return true
    }

    private func runDrainPause(
        _ delay: Duration, storing store: (Task<Void, Error>) -> Void
    ) async -> Result<Void, Error> {
        let pause = Task { [sleep] in try await sleep(delay) }
        store(pause)
        return await withTaskCancellationHandler {
            await pause.result
        } onCancel: {
            pause.cancel()
        }
    }

    private static func normalizedRetryAfter(_ delay: TimeInterval?) -> TimeInterval? {
        guard let delay, delay.isFinite, delay > 0 else { return nil }
        return min(delay, AlarmPresenceContract.maximumRetryAfter)
    }

    private func dropPending() {
        desired = nil
        cancelForegroundRetry()
        failedBackgroundWakes = 0
    }

    static func backoff(_ attempt: Int) -> TimeInterval {
        switch attempt {
        case ...1: 5
        case 2: 30
        default: 120
        }
    }
}

extension PresenceReporter.Notice {
    var message: LocalizedStringResource {
        switch self {
        case .locationDenied, .needsAlways:
            "To report when you’re away, set Vesta’s location access to Always in iOS Settings."
        case .locationFailed:
            "Couldn’t use your location. Try again."
        case .monitoringFailed:
            "Vesta can’t notice when you leave home."
        case .optOutFailed: DevicePairingError.storage.message
        case .saveFailed: "Couldn’t save the change. Try again."
        }
    }

    var offersOpenSettings: Bool {
        switch self {
        case .locationDenied, .needsAlways: true
        case .locationFailed, .monitoringFailed, .optOutFailed, .saveFailed: false
        }
    }
}
