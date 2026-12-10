import Foundation
import Observation

/// Schedules the periodic presence refresh so hestia's 24 h staleness never marks an enrolled iPhone unknown.
@MainActor
protocol PresenceRefreshScheduling: AnyObject {
    func schedule()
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
        case locationDenied, needsAlways, locationFailed, monitoringFailed
    }

    static let maxRetryAttempts = 3
    static let backgroundPolls = 25

    private(set) var isEnabled: Bool
    private(set) var hasHome: Bool
    private(set) var authorization: PresenceLocationAuthorization
    private(set) var notice: Notice?
    private(set) var isSettingHome = false
    /// hestia refused this device's report (401/403): the token must be paired again with presence.
    private(set) var reportingRefused = false
    /// The last state hestia accepted in this launch.
    private(set) var lastReported: ReportedPresence?

    @ObservationIgnored private let api: (any PresenceReportingAPI)?
    @ObservationIgnored private let location: any PresenceLocationProviding
    @ObservationIgnored private let store: any PresenceHomeStoring
    @ObservationIgnored private let scheduler: (any PresenceRefreshScheduling)?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// The origin and credential a report may use now, or nil when none may be sent.
    @ObservationIgnored var target: @MainActor () -> PresenceReportTarget? = { nil }
    /// False once this session's capabilities are known to lack `presence.report`.
    @ObservationIgnored var isAllowed: @MainActor () -> Bool = { false }

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var desired: (state: ReportedPresence, revision: Int)?
    @ObservationIgnored private var drainID: UUID?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var awaitingState = false
    @ObservationIgnored private var requestedAlways = false
    /// The device-only store was unreadable at launch (locked before the first unlock).
    @ObservationIgnored private var awaitingStore = false
    /// The signed-in account, kept to reconcile a record that becomes readable later.
    @ObservationIgnored private var currentAccount: PresenceBinding?

    init(api: (any PresenceReportingAPI)?,
         location: any PresenceLocationProviding,
         store: any PresenceHomeStoring,
         scheduler: (any PresenceRefreshScheduling)? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.api = api
        self.location = location
        self.store = store
        self.scheduler = scheduler
        self.sleep = sleep
        isEnabled = false
        hasHome = false
        authorization = location.authorization
        location.onEvent = { [weak self] event in self?.handle(event) }
        loadFromStore()
    }

    /// Restores the persisted intent, home point and pending place. While the device-only store is
    /// unreadable (before the first unlock since boot) nothing is cleared; a later refresh loads it.
    private func loadFromStore() {
        guard store.isAvailable else {
            awaitingStore = true
            return
        }
        awaitingStore = false
        if let currentAccount { reconcile(currentAccount) }
        isEnabled = store.isEnabled
        hasHome = store.isEnabled && store.loadHome() != nil
        if isEnabled, let pending = store.pendingState {
            // A wake recorded by an earlier process is delivered once a credential is usable.
            desired = (pending, 0)
        }
        if isMonitoringReady {
            startMonitoringIfReady()
        } else if !isEnabled {
            // Nothing stays monitored or scheduled from an earlier opt-in that has since been turned off.
            location.stopMonitoring()
            scheduler?.cancel()
            store.clearHome()
            store.pendingState = nil
        }
    }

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

    /// Opted in, a home point is set, and iOS lets the region wake Vesta.
    var isMonitoringReady: Bool { isEnabled && hasHome && authorization == .always }

    // MARK: - Settings

    func setEnabled(_ enabled: Bool, for binding: PresenceBinding? = nil) {
        guard enabled else {
            stop(clearingOptIn: true)
            return
        }
        let consent = PresenceDeviceRecord(isEnabled: true, account: binding?.accountDigest, binding: binding)
        // An opt-in that cannot be stored stays off.
        guard reloadIfNeeded(), !isEnabled, store.update({ $0 = consent }) else { return }
        isEnabled = true
        reportingRefused = false
        notice = nil
        requestedAlways = false
        requestPermission()
    }

    /// Saves the current fix as home. The coordinates are stored on this iPhone only.
    func setHomeHere() async {
        guard isEnabled, !isSettingHome else { return }
        guard authorization == .whenInUse || authorization == .always else {
            requestPermission()
            return
        }
        isSettingHome = true
        let captured = generation
        defer { if captured == generation { isSettingHome = false } }
        do {
            let home = try await location.currentLocation()
            guard captured == generation, isEnabled, home.isValid else { return }
            try store.saveHome(home)
            hasHome = true
            notice = nil
            // A place recorded for the previous home must not be sent for the new one.
            revision += 1
            desired = nil
            store.pendingState = nil
            startMonitoringIfReady()
        } catch {
            guard captured == generation else { return }
            notice = .locationFailed
        }
    }

    /// Ties the intent, home point, and pending place to one (origin, actor). Another account or server
    /// never inherits them: a mismatch stops and clears everything. A record that is unreadable now is
    /// reconciled before it can enable anything.
    func bind(_ binding: PresenceBinding?) {
        guard let binding else { return }
        currentAccount = binding
        if awaitingStore { reloadIfNeeded() } else { reconcile(binding) }
    }

    private func reconcile(_ binding: PresenceBinding) {
        let key = binding.accountDigest
        if let bound = store.account, bound != key, store.isEnabled || hasHome || store.pendingState != nil {
            stop(clearingOptIn: true)
        }
        guard store.isEnabled else { return }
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
    /// binding, so a process exit right after the commit cannot report to the old account. Returns the
    /// removed binding; `bind` it again if the session did not change after all.
    func suspendBinding(unless next: PresenceBinding? = nil) -> PresenceBinding? {
        guard reloadIfNeeded() else {
            // Unreadable: a sign-out withdraws consent outright, a login reconciles once it is readable.
            if next == nil { stop(clearingOptIn: true) }
            return nil
        }
        guard let binding, binding != next else { return nil }
        if store.update({ $0.binding = nil }) { return binding }
        stop(clearingOptIn: true)
        return nil
    }

    /// No session was restored. An opt-in without its binding is a sign-out that was interrupted.
    func finishInterruptedSignOut() {
        if isEnabled, binding == nil { stop(clearingOptIn: true) }
    }

    // MARK: - Lifecycle

    /// Foreground: ask iOS whether this iPhone is inside the home region and report the answer.
    func refresh() {
        reloadIfNeeded()
        deliverPending()
        guard isMonitoringReady, isAllowed() else { return }
        awaitingState = true
        location.requestState()
    }

    /// Sends a place recorded while access or the credential was not yet usable, as soon as it is.
    /// Called whenever authorization resolves, independent of any screen.
    func deliverPending() {
        reloadIfNeeded()
        guard isEnabled else { return }
        // Retries a vote (or its removal) whose write failed.
        store.pendingState = desired?.state
        if desired != nil { startDrain() }
    }

    /// The periodic refresh. Waits a bounded time for the state and the report, then reschedules.
    func backgroundRefresh() async {
        reloadIfNeeded()
        guard isEnabled, isMonitoringReady || desired != nil else { return }
        scheduler?.schedule()
        let captured = generation
        refresh()
        for _ in 0..<Self.backgroundPolls {
            guard captured == generation, awaitingState || drainTask != nil else { return }
            do { try await sleep(.seconds(1)) } catch { return }
        }
    }

    /// Disable, unpair, logout, or a removed grant: stop monitoring, delete the home point, and send nothing more.
    /// `clearingOptIn` is false for Unpair, so the next pairing still asks hestia for presence.
    func stop(clearingOptIn: Bool) {
        generation += 1
        revision += 1
        desired = nil
        drainID = nil
        drainTask?.cancel()
        drainTask = nil
        awaitingState = false
        isSettingHome = false
        location.stopMonitoring()
        scheduler?.cancel()
        store.clearHome()
        store.pendingState = nil
        hasHome = false
        notice = nil
        reportingRefused = false
        if clearingOptIn {
            store.clearConsent()
            isEnabled = false
        }
    }

    // MARK: - Location events

    func handle(_ event: PresenceLocationEvent) {
        switch event {
        case .authorizationChanged(let status):
            authorization = status
            guard isEnabled else { return }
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
            report(.home)
        case .exited:
            reloadIfNeeded()
            report(.away)
        case .determined(let state):
            awaitingState = false
            if let state { report(state) }
        case .monitoringFailed:
            awaitingState = false
            if isEnabled { notice = .monitoringFailed }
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
        guard isMonitoringReady, let home = store.loadHome() else { return }
        // Register only when the home point or the monitoring state changed, not on every publish.
        if location.monitoredHome != home {
            location.startMonitoring(home: home, radius: AlarmPresenceContract.homeRadius)
        }
        scheduler?.schedule()
        refresh()
    }

    // MARK: - Reporting

    private func report(_ state: ReportedPresence) {
        // Opted in is enough to keep the place: a briefly unknown home or credential must not drop it.
        guard isEnabled, isAllowed() else { return }
        revision += 1
        desired = (state, revision)
        store.pendingState = state
        scheduler?.schedule()
        startDrain()
    }

    private func startDrain() {
        guard drainTask == nil else { return }
        let id = UUID()
        drainID = id
        drainTask = Task { [weak self] in await self?.drain(id: id) }
    }

    private func drain(id: UUID) async {
        defer {
            if drainID == id {
                drainID = nil
                drainTask = nil
            }
        }
        var attempt = 0
        while drainID == id, let next = desired {
            // Without a usable credential the newest state waits for the next foreground or refresh.
            guard isEnabled, isAllowed(), let api, let target = target() else { return }
            let captured = generation
            do {
                _ = try await api.reportPresence(next.state, to: target)
                guard captured == generation, drainID == id else { return }
                attempt = 0
                reportingRefused = false
                lastReported = next.state
                if desired?.revision == next.revision {
                    desired = nil
                    store.pendingState = nil
                }
            } catch {
                guard captured == generation, drainID == id else { return }
                let failure = error as? PresenceReportFailure
                // Fence by credential and revision: a failure for an old bearer or a superseded state
                // must not drop a newer place or ask for a new pairing. Try the newest state again.
                let superseded = desired?.revision != next.revision || self.target() != target
                switch failure {
                case .unauthorized, .unavailable, .rejected:
                    if superseded {
                        attempt += 1
                        guard attempt <= Self.maxRetryAttempts else { return }
                        continue
                    }
                    if failure == .unauthorized { reportingRefused = true }
                    dropPending()
                    return
                case .retryable, nil:
                    attempt += 1
                    guard attempt <= Self.maxRetryAttempts else { return }
                    let delay: TimeInterval
                    if case .retryable(let retryAfter?) = failure { delay = retryAfter } else { delay = Self.backoff(attempt) }
                    do { try await sleep(.seconds(delay)) } catch { return }
                }
            }
        }
    }

    private func dropPending() {
        desired = nil
        store.pendingState = nil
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
        case .locationFailed, .monitoringFailed:
            "Couldn’t use your location. Try again."
        }
    }
}
