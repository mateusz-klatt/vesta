import CoreLocation
import Foundation
import Security

/// Location permission as the away alarm needs it.
enum PresenceLocationAuthorization: Equatable, Sendable {
    case notDetermined, whenInUse, always, denied
}

/// A home point stored only on this iPhone. It is never sent, logged, or shown.
struct HomeLocation: Codable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool { CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: latitude, longitude: longitude)) }
}

enum PresenceLocationEvent: Equatable, Sendable {
    case authorizationChanged(PresenceLocationAuthorization)
    case entered
    case exited
    /// The answer to `requestState()`: inside is home, outside is away.
    case determined(ReportedPresence?)
    case monitoringFailed
}

enum PresenceLocationError: Error, Equatable {
    case unavailable
}

/// CoreLocation behind a seam so the reporting logic is testable without a device.
@MainActor
protocol PresenceLocationProviding: AnyObject {
    var authorization: PresenceLocationAuthorization { get }
    /// The home region iOS is monitoring now, including one registered by an earlier process.
    var monitoredHome: HomeLocation? { get }
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)? { get set }
    func requestWhenInUse()
    func requestAlways()
    /// One fix for "Set home here". No continuous GPS.
    func currentLocation() async throws -> HomeLocation
    func startMonitoring(home: HomeLocation, radius: Double)
    /// Stops every region this app monitors, whatever this process believes is active.
    func stopMonitoring()
    func requestState()
}

/// Region monitoring (entry and exit) around the stored home point.
@MainActor
final class CoreLocationPresenceProvider: NSObject, PresenceLocationProviding {
    /// Each home gets its own identifier, so a late callback for a previous home is never taken for the new one.
    nonisolated static let regionPrefix = "ie.klatt.vesta.presence.home."

    private let manager: CLLocationManager
    private var locationWaiters: [CheckedContinuation<HomeLocation, any Error>] = []
    /// The identifier of the home region now registered, or nil.
    private(set) var currentIdentifier: String?
    /// The current region's registration is not confirmed yet (no didStartMonitoring).
    private var awaitingStart = false
    /// requestState() arrived before the registration was confirmed.
    private(set) var hasDeferredStateRequest = false
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?

    override init() {
        manager = CLLocationManager()
        super.init()
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        currentIdentifier = manager.monitoredRegions.first { $0.identifier.hasPrefix(Self.regionPrefix) }?.identifier
        manager.delegate = self
    }

    /// The region registered by this process, if any.
    private var registeredRegion: CLCircularRegion?

    private var currentRegion: CLCircularRegion? {
        guard let currentIdentifier else { return nil }
        if let registeredRegion, registeredRegion.identifier == currentIdentifier { return registeredRegion }
        return manager.monitoredRegions.first { $0.identifier == currentIdentifier } as? CLCircularRegion
    }

    var authorization: PresenceLocationAuthorization { Self.map(manager.authorizationStatus) }

    nonisolated static func map(_ status: CLAuthorizationStatus) -> PresenceLocationAuthorization {
        switch status {
        case .notDetermined: .notDetermined
        case .authorizedWhenInUse: .whenInUse
        case .authorizedAlways: .always
        default: .denied
        }
    }

    nonisolated static func presence(for state: CLRegionState) -> ReportedPresence? {
        switch state {
        case .inside: .home
        case .outside: .away
        default: nil
        }
    }

    func requestWhenInUse() { manager.requestWhenInUseAuthorization() }
    func requestAlways() { manager.requestAlwaysAuthorization() }

    func currentLocation() async throws -> HomeLocation {
        try await withCheckedThrowingContinuation { continuation in
            locationWaiters.append(continuation)
            if locationWaiters.count == 1 { manager.requestLocation() }
        }
    }

    func startMonitoring(home: HomeLocation, radius: Double) {
        stopMonitoring()
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else {
            onEvent?(.monitoringFailed)
            return
        }
        let identifier = Self.regionPrefix + UUID().uuidString
        let region = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: home.latitude, longitude: home.longitude),
            radius: min(radius, manager.maximumRegionMonitoringDistance), identifier: identifier
        )
        region.notifyOnEntry = true
        region.notifyOnExit = true
        currentIdentifier = identifier
        registeredRegion = region
        awaitingStart = true
        manager.startMonitoring(for: region)
    }

    var monitoredHome: HomeLocation? {
        guard let region = currentRegion else { return nil }
        return HomeLocation(latitude: region.center.latitude, longitude: region.center.longitude)
    }

    func stopMonitoring() {
        // All regions, not only the home one: Vesta monitors nothing else, and a region left by an
        // earlier process must not keep waking a signed-out or opted-out iPhone.
        for region in manager.monitoredRegions {
            manager.stopMonitoring(for: region)
        }
        currentIdentifier = nil
        registeredRegion = nil
        awaitingStart = false
        hasDeferredStateRequest = false
    }

    /// Asks for the current region's state, only once iOS has confirmed its registration.
    func requestState() {
        guard currentIdentifier != nil else { return }
        guard !awaitingStart, let region = currentRegion else {
            hasDeferredStateRequest = true
            return
        }
        hasDeferredStateRequest = false
        manager.requestState(for: region)
    }

    /// Delegate callbacks count only for the region registered now.
    func isCurrent(_ identifier: String?) -> Bool {
        identifier != nil && identifier == currentIdentifier
    }

    func didStartMonitoring(_ identifier: String) {
        guard isCurrent(identifier) else { return }
        awaitingStart = false
        if hasDeferredStateRequest { requestState() }
    }

    private func finishLocation(_ result: Result<HomeLocation, any Error>) {
        let waiters = locationWaiters
        locationWaiters = []
        for waiter in waiters { waiter.resume(with: result) }
    }
}

extension CoreLocationPresenceProvider: CLLocationManagerDelegate {
    // The manager is created on the main thread, so CoreLocation calls back on it.
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = Self.map(manager.authorizationStatus)
        MainActor.assumeIsolated { onEvent?(.authorizationChanged(status)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fix = locations.last.map { HomeLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        MainActor.assumeIsolated {
            finishLocation(fix.map { .success($0) } ?? .failure(PresenceLocationError.unavailable))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated { finishLocation(.failure(PresenceLocationError.unavailable)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didStartMonitoringFor region: CLRegion) {
        let identifier = region.identifier
        MainActor.assumeIsolated { didStartMonitoring(identifier) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        let identifier = region.identifier
        MainActor.assumeIsolated { if isCurrent(identifier) { onEvent?(.entered) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        let identifier = region.identifier
        MainActor.assumeIsolated { if isCurrent(identifier) { onEvent?(.exited) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        let identifier = region.identifier
        let presence = Self.presence(for: state)
        MainActor.assumeIsolated { if isCurrent(identifier) { onEvent?(.determined(presence)) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?,
                                     withError error: any Error) {
        let identifier = region?.identifier
        MainActor.assumeIsolated { if isCurrent(identifier) { onEvent?(.monitoringFailed) } }
    }
}

/// Device-only storage for the away-alarm opt-in and home point.
@MainActor
protocol PresenceHomeStoring: AnyObject {
    var isEnabled: Bool { get set }
    /// A digest of the (origin, actor) the intent and home belong to.
    var account: String? { get set }
    /// The newest region state not yet accepted by hestia, kept across a process exit.
    var pendingState: ReportedPresence? { get set }
    func loadHome() -> HomeLocation?
    func saveHome(_ home: HomeLocation) throws
    func clearHome()
}

/// The opt-in flag lives in UserDefaults. The home point lives in the Keychain, readable after
/// the first unlock (region wakes arrive while locked) and never migrated off this device.
@MainActor
final class KeychainPresenceHomeStore: PresenceHomeStoring {
    private static let service = "ie.klatt.vesta.presence"
    private static let account = "home"
    private static let enabledKey = "vesta.presence.enabled"
    private static let pendingKey = "vesta.presence.pending"
    private static let accountKey = "vesta.presence.account"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    var account: String? {
        get { defaults.string(forKey: Self.accountKey) }
        set { defaults.set(newValue, forKey: Self.accountKey) }
    }

    var pendingState: ReportedPresence? {
        get { defaults.string(forKey: Self.pendingKey).flatMap(ReportedPresence.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: Self.pendingKey) }
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func loadHome() -> HomeLocation? {
        var query = Self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let home = try? JSONDecoder().decode(HomeLocation.self, from: data), home.isValid else { return nil }
        return home
    }

    func saveHome(_ home: HomeLocation) throws {
        let data = try JSONEncoder().encode(home)
        clearHome()
        var item = Self.query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw DevicePairingError.storage }
    }

    func clearHome() {
        SecItemDelete(Self.query as CFDictionary)
    }
}
