import BackgroundTasks
import Foundation

/// BGAppRefreshTask for the presence refresh. iOS decides when it runs; asking for
/// about every 6 h keeps an enrolled iPhone well inside hestia's 24 h staleness.
@MainActor
final class BackgroundPresenceRefreshScheduler: PresenceRefreshScheduling {
    static let identifier = "ie.klatt.vesta.presence-refresh"
    static let interval: TimeInterval = 6 * 60 * 60
    static let shared = BackgroundPresenceRefreshScheduler()

    private let submit: @MainActor (BGAppRefreshTaskRequest) throws -> Void
    private var hasLaunched = false
    /// A request made before the launch finished.
    private var isWaiting = false

    init(submit: @escaping @MainActor (BGAppRefreshTaskRequest) throws -> Void = { try BGTaskScheduler.shared.submit($0) }) {
        self.submit = submit
    }

    /// SwiftUI has registered the `.backgroundTask` handler by now. iOS ends an app that submits a request before
    /// that, and the opt-in is restored, and scheduled, while `VestaApp` is still being created.
    func appDidFinishLaunching() {
        hasLaunched = true
        guard isWaiting else { return }
        isWaiting = false
        schedule()
    }

    func schedule() {
        guard hasLaunched else {
            isWaiting = true
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.interval)
        // A refused request (for example Background App Refresh is off) leaves foreground and region wakes.
        try? submit(request)
    }

    func cancel() {
        isWaiting = false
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
