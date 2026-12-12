import BackgroundTasks
import Foundation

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
    var onRefresh: @MainActor () async -> Void = {}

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
        let refresh = Task {
            await onRefresh()
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        // iOS calls this on a queue of its own.
        task.expirationHandler = { @Sendable in refresh.cancel() }
    }

    func schedule() {
        guard isRegistered else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.interval)
        // A refused request (for example Background App Refresh is off) leaves foreground and region wakes.
        try? submit(request)
    }

    func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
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
