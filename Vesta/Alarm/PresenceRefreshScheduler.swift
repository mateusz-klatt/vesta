import BackgroundTasks
import Foundation
import UIKit

/// What Vesta uses of a running `BGTask`.
@MainActor
protocol BackgroundRefreshTask: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

extension BGTask: BackgroundRefreshTask {}

/// BGAppRefreshTask for the presence refresh. iOS decides when it runs; asking for
/// about every 6 h keeps an enrolled iPhone well inside hestia's 24 h staleness.
@MainActor
final class BackgroundPresenceRefreshScheduler: PresenceRefreshScheduling {
    static let identifier = "ie.klatt.vesta.presence-refresh"
    static let interval: TimeInterval = 6 * 60 * 60
    static let shared = BackgroundPresenceRefreshScheduler()

    typealias Handler = @MainActor (any BackgroundRefreshTask) -> Void
    private let registerHandler: @MainActor (@escaping Handler) -> Bool
    private let submit: @MainActor (BGAppRefreshTaskRequest) throws -> Void
    private var isRegistered = false
    /// The refresh a background task runs.
    var onRefresh: @MainActor () async -> Bool = { true }

    init(registerHandler: @escaping @MainActor (@escaping Handler) -> Bool = { handler in
             BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { handler($0) }
         },
         submit: @escaping @MainActor (BGAppRefreshTaskRequest) throws -> Void = { try BGTaskScheduler.shared.submit($0) }) {
        self.registerHandler = registerHandler
        self.submit = submit
    }

    /// Call first in `VestaApp.init`. iOS ends an app that submits a request without a registered handler, and
    /// the stored opt-in schedules one while `AppState` is created. SwiftUI's `.backgroundTask` registers too late.
    func register() {
        guard !isRegistered else { return }
        isRegistered = registerHandler { [weak self] task in self?.run(task) }
    }

    private func run(_ task: any BackgroundRefreshTask) {
        var completed = false
        let finish: @MainActor (Bool) -> Void = { success in
            guard !completed else { return }
            completed = true
            task.expirationHandler = nil
            task.setTaskCompleted(success: success)
        }
        let refresh = Task {
            let success = await onRefresh()
            finish(success && !Task.isCancelled)
        }
        // Expiration can arrive on another queue. Only the refresh's wait is cancelled.
        task.expirationHandler = { @Sendable in
            refresh.cancel()
            Task { @MainActor in finish(false) }
        }
    }

    func schedule(retryInterval: TimeInterval? = nil) {
        guard isRegistered else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: retryInterval ?? Self.interval)
        // A refused request (for example Background App Refresh is off) leaves foreground and region wakes.
        try? submit(request)
    }

    func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
    }
}

/// `UIApplication` background task assertions, behind a seam so expiration and single-end are testable.
@MainActor
protocol PresenceBackgroundTaskRunning: AnyObject {
    var isInBackground: Bool { get }
    func beginBackgroundTask(expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

@MainActor
final class SystemPresenceBackgroundTasks: PresenceBackgroundTaskRunning {
    static let name = "ie.klatt.vesta.presence-report"
    var isInBackground: Bool { UIApplication.shared.applicationState == .background }

    func beginBackgroundTask(expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: Self.name, expirationHandler: expirationHandler)
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

/// Used where no device location may be touched (an injected test API).
@MainActor
final class InertPresenceLocation: PresenceLocationProviding {
    var authorization: PresenceLocationAuthorization { .notDetermined }
    var monitoredHome: HomeLocation? { nil }
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?
    func requestWhenInUse() {}
    func requestAlways() {}
    func currentLocation() async throws -> HomeLocation { throw PresenceLocationError.unavailable }
    func startMonitoring(home: HomeLocation, radius: Double) {}
    func stopMonitoring() {}
    func requestState() {}
}

/// In-memory opt-in and home point, for an injected test API.
@MainActor
final class MemoryPresenceHomeStore: PresenceHomeStoring {
    private(set) var record = PresenceDeviceRecord()
    private var home: HomeLocation?
    private var withdrawal: PresenceWithdrawal?

    @discardableResult
    func update(_ change: (inout PresenceDeviceRecord) -> Void) -> Bool {
        change(&record)
        return true
    }
    @discardableResult
    func clearConsent() -> Bool {
        record = PresenceDeviceRecord()
        return true
    }
    func loadHome() -> HomeLocation? { home }
    func saveHome(_ home: HomeLocation) throws { self.home = home }
    func clearHome() { home = nil }
    func loadWithdrawal() -> PresenceWithdrawal? { withdrawal }
    func saveWithdrawal(_ withdrawal: PresenceWithdrawal?) { self.withdrawal = withdrawal }
}
