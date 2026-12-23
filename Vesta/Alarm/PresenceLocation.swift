import CoreLocation
import CryptoKit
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
    private var stateRequestInFlight = false
    private var lastAuthorization: PresenceLocationAuthorization
    var onEvent: (@MainActor (PresenceLocationEvent) -> Void)?

    init(manager: CLLocationManager = CLLocationManager()) {
        self.manager = manager
        lastAuthorization = Self.map(manager.authorizationStatus)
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
        // iOS lists a region only once it has registered it.
        if let registeredRegion { manager.stopMonitoring(for: registeredRegion) }
        currentIdentifier = nil
        registeredRegion = nil
        awaitingStart = false
        hasDeferredStateRequest = false
        stateRequestInFlight = false
    }

    /// Asks for the current region's state, only once iOS has confirmed its registration.
    func requestState() {
        guard currentIdentifier != nil else { return }
        guard !awaitingStart, let region = currentRegion else {
            hasDeferredStateRequest = true
            return
        }
        hasDeferredStateRequest = false
        stateRequestInFlight = true
        manager.requestState(for: region)
    }

    /// Delegate callbacks count only for the region registered now.
    func isCurrent(_ identifier: String?) -> Bool {
        identifier != nil && identifier == currentIdentifier
    }

    func didStartMonitoring(_ identifier: String) {
        guard isCurrent(identifier) else {
            // Monitoring was stopped or moved while iOS was still registering this region.
            for region in manager.monitoredRegions where region.identifier == identifier {
                manager.stopMonitoring(for: region)
            }
            return
        }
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
        MainActor.assumeIsolated {
            // The manager announces its initial authorization, which the reporter has already read.
            guard status != .always || lastAuthorization != .always else { return }
            lastAuthorization = status
            onEvent?(.authorizationChanged(status))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fix = locations.last.map { HomeLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        MainActor.assumeIsolated {
            finishLocation(fix.map { .success($0) } ?? .failure(PresenceLocationError.unavailable))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated {
            finishLocation(.failure(PresenceLocationError.unavailable))
            if stateRequestInFlight {
                stateRequestInFlight = false
                onEvent?(.determined(nil))
            }
        }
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
        MainActor.assumeIsolated {
            guard isCurrent(identifier) else { return }
            stateRequestInFlight = false
            onEvent?(.determined(presence))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?,
                                     withError error: any Error) {
        let identifier = region?.identifier
        let isDelayed = (error as? CLError)?.code == .regionMonitoringResponseDelayed
        MainActor.assumeIsolated {
            guard let currentIdentifier, identifier == nil || identifier == currentIdentifier else { return }
            if isDelayed {
                guard identifier != nil || awaitingStart else { return }
                // iOS still delivers events for this region, even if it never confirms registration separately.
                didStartMonitoring(currentIdentifier)
                return
            }
            // Nothing is monitored now, so the next start registers the region again.
            stopMonitoring()
            onEvent?(.monitoringFailed)
        }
    }
}

/// The (origin, actor) the opt-in belongs to. A cold region wake on a locked iPhone cannot read the
/// session record (unlocked-only), so it finds the device token through this binding instead.
/// It holds no credential.
struct PresenceBinding: Codable, Equatable, Sendable {
    let origin: URL
    let actor: String

    init(origin: URL, actor: String) {
        self.origin = origin
        self.actor = actor
    }

    init?(session: BoundSession?) {
        guard let session, let actor = session.actor, !actor.isEmpty else { return nil }
        self.init(origin: session.origin, actor: actor)
    }

    /// The digest stored as the account the intent and home point belong to.
    var accountDigest: String {
        SHA256.hash(data: Data("\(origin.absoluteString)\n\(actor)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// An enrollment a manager removed: hestia withdrew `presence.report` from this device of this account.
/// It is separate from the opt-in, which stays for the next pairing.
struct PresenceWithdrawal: Codable, Equatable, Sendable {
    let account: String
    let deviceID: String
}

struct PendingPresenceWithdrawal: Codable, Equatable, Sendable {
    let id: UUID
    let binding: PresenceBinding
    var retryAfter: Date?
}

/// Device-only storage for the away-alarm opt-in and home point.
@MainActor
protocol PresenceHomeStoring: AnyObject {
    /// False while the device-only record cannot be read (for example before the first unlock since
    /// boot). Nothing may be cleared or overwritten from defaults then; the caller reloads later.
    var isAvailable: Bool { get }
    /// The last record known to be persisted.
    var record: PresenceDeviceRecord { get }
    /// Persists a change. False when it could not be written: `record` then keeps its last persisted value.
    @discardableResult
    func update(_ change: (inout PresenceDeviceRecord) -> Void) -> Bool
    /// Withdraws the opt-in with everything tied to it. False when the stored opt-in could not be removed.
    @discardableResult
    func clearConsent() -> Bool
    /// The account digest of an opt-in an earlier build stored on this very iPhone, until `resolveLegacy`.
    var legacyAccount: String? { get }
    /// Carries the legacy opt-in over to `binding` if it is the same account, and discards it otherwise.
    func resolveLegacy(for binding: PresenceBinding)
    /// Reads the device-only record again after it was unavailable.
    func reload()
    func loadHome() -> HomeLocation?
    func saveHome(_ home: HomeLocation) throws
    func clearHome()
    func loadWithdrawal() -> PresenceWithdrawal?
    /// Nil removes it.
    func saveWithdrawal(_ withdrawal: PresenceWithdrawal?)
}

extension PresenceHomeStoring {
    func loadWithdrawal() -> PresenceWithdrawal? { nil }
    func saveWithdrawal(_ withdrawal: PresenceWithdrawal?) {}
    var isAvailable: Bool { true }
    var legacyAccount: String? { nil }
    func resolveLegacy(for binding: PresenceBinding) {}
    func reload() {}

    var isEnabled: Bool {
        get { record.isEnabled }
        set { update { $0.isEnabled = newValue } }
    }

    /// A digest of the (origin, actor) the intent and home belong to.
    var account: String? {
        get { record.account }
        set { update { $0.account = newValue } }
    }

    /// The account in clear, for a report sent without a session. Present only with an active opt-in, and
    /// removed before a sign-out or account switch commits, so without a session it means the session expired.
    var binding: PresenceBinding? {
        get { record.binding }
        set { update { $0.binding = newValue } }
    }
}

/// The opt-in, account and binding the reporter persists, as one device-only item. A place hestia has not
/// accepted yet is not part of it: after a relaunch only the region's current state may be reported.
struct PresenceDeviceRecord: Codable, Equatable, Sendable {
    var isEnabled = false
    var account: String?
    var binding: PresenceBinding?
    /// Identifies one opt-in of one account. A home point stored under another one is ignored.
    /// Nil for an opt-in carried over from an earlier build, whose home point has none either.
    var consentID: UUID?
    /// The user asked to join the alarm, and this iPhone enrolls once it can report. It outlives a relaunch.
    var enrollmentPending: Bool?
    /// The user unpaired this iPhone: the home point stays, but nothing watches it until a token is installed.
    var isUnpaired: Bool?
    /// hestia ended this iPhone's enrollment, for example because a manager removed it.
    var isRemoved: Bool?
    var pendingWithdrawal: PendingPresenceWithdrawal?
    /// An earlier DELETE may have withdrawn the grant from the previous bearer.
    var reenrollAfterWithdrawal: UUID?
}

/// Everything lives in the Keychain as this-device-only items readable after the first unlock, so a
/// region wake on a locked iPhone can report and a backup restored onto another iPhone does not carry
/// the consent. An opt-in an earlier build kept in UserDefaults may come from such a backup, so it counts
/// only next to that build's home point, which never leaves the iPhone. Otherwise the user opts in again.
@MainActor
final class KeychainPresenceHomeStore: PresenceHomeStoring {
    static let service = "ie.klatt.vesta.presence"
    static let homeAccount = "home"
    static let stateAccount = "state"
    static let withdrawalAccount = "withdrawn"
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    static let legacyEnabledKey = "vesta.presence.enabled"
    static let legacyAccountKey = "vesta.presence.account"
    static let legacyPendingKey = "vesta.presence.pending"
    /// Set until a withdrawn opt-in is really gone from the Keychain. It can only ever turn presence off.
    static let optedOutKey = "vesta.presence.optedOut"

    private struct StoredHome: Codable {
        let latitude: Double
        let longitude: Double
        let consentID: UUID?
    }

    private let defaults: UserDefaults
    private let keychain: any DeviceTokenKeychain
    private(set) var record = PresenceDeviceRecord()
    private(set) var isAvailable = false
    private(set) var legacyAccount: String?

    init(defaults: UserDefaults = .standard, keychain: any DeviceTokenKeychain = SystemDeviceTokenKeychain()) {
        self.defaults = defaults
        self.keychain = keychain
        defaults.removeObject(forKey: Self.legacyPendingKey)
        reload()
    }

    func reload() {
        guard finishOptOut() else {
            record = PresenceDeviceRecord()
            isAvailable = true
            return
        }
        switch read(Self.stateAccount) {
        case .found(let data):
            // A record this build cannot decode is treated as absent: the user opts in again.
            record = (try? JSONDecoder().decode(PresenceDeviceRecord.self, from: data)) ?? PresenceDeviceRecord()
            isAvailable = true
            discardLegacy()
        case .absent:
            record = PresenceDeviceRecord()
            isAvailable = loadLegacy()
        case .unavailable:
            record = PresenceDeviceRecord()
            isAvailable = false
        }
    }

    /// False when it cannot be told yet whether the legacy opt-in belongs to this iPhone.
    private func loadLegacy() -> Bool {
        guard defaults.bool(forKey: Self.legacyEnabledKey), let account = defaults.string(forKey: Self.legacyAccountKey) else {
            discardLegacy()
            return true
        }
        switch read(Self.homeAccount) {
        case .found(let data):
            guard let home = try? JSONDecoder().decode(StoredHome.self, from: data), home.consentID == nil else { fallthrough }
            legacyAccount = account
            return true
        case .absent:
            discardLegacy()
            return true
        case .unavailable:
            return false
        }
    }

    func resolveLegacy(for binding: PresenceBinding) {
        guard let legacyAccount else { return }
        guard legacyAccount == binding.accountDigest else { return discardLegacy() }
        // A failed write keeps the legacy opt-in for the next attempt.
        update { $0 = PresenceDeviceRecord(isEnabled: true, account: legacyAccount, binding: binding) }
    }

    private func discardLegacy() {
        legacyAccount = nil
        defaults.removeObject(forKey: Self.legacyEnabledKey)
        defaults.removeObject(forKey: Self.legacyAccountKey)
    }

    @discardableResult
    func update(_ change: (inout PresenceDeviceRecord) -> Void) -> Bool {
        // Never overwrite a record that could not be read.
        guard isAvailable, finishOptOut() else { return false }
        var next = record
        change(&next)
        guard next != record else { return true }
        guard persist(next) else { return false }
        record = next
        discardLegacy()
        return true
    }

    @discardableResult
    func clearConsent() -> Bool {
        // Marked first, so a Keychain that fails now cannot bring the opt-in back in a later launch.
        defaults.set(true, forKey: Self.optedOutKey)
        record.pendingWithdrawal = nil
        record.reenrollAfterWithdrawal = nil
        return finishOptOut()
    }

    /// True once no withdrawn opt-in is left in the Keychain.
    private func finishOptOut() -> Bool {
        guard defaults.bool(forKey: Self.optedOutKey) else { return true }
        discardLegacy()
        let status = keychain.delete(Self.query(Self.stateAccount))
        guard status == errSecSuccess || status == errSecItemNotFound || persist(PresenceDeviceRecord()) else { return false }
        record = PresenceDeviceRecord()
        defaults.removeObject(forKey: Self.optedOutKey)
        return true
    }

    private func persist(_ record: PresenceDeviceRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return write(data, account: Self.stateAccount)
    }

    func loadHome() -> HomeLocation? {
        guard case .found(let data) = read(Self.homeAccount),
              let stored = try? JSONDecoder().decode(StoredHome.self, from: data),
              stored.consentID == record.consentID else { return nil }
        let home = HomeLocation(latitude: stored.latitude, longitude: stored.longitude)
        return home.isValid ? home : nil
    }

    func saveHome(_ home: HomeLocation) throws {
        let stored = StoredHome(latitude: home.latitude, longitude: home.longitude, consentID: record.consentID)
        guard write(try JSONEncoder().encode(stored), account: Self.homeAccount) else { throw DevicePairingError.storage }
    }

    func clearHome() {
        _ = keychain.delete(Self.query(Self.homeAccount))
    }

    func loadWithdrawal() -> PresenceWithdrawal? {
        guard case .found(let data) = read(Self.withdrawalAccount) else { return nil }
        return try? JSONDecoder().decode(PresenceWithdrawal.self, from: data)
    }

    func saveWithdrawal(_ withdrawal: PresenceWithdrawal?) {
        if let withdrawal, let data = try? JSONEncoder().encode(withdrawal) {
            _ = write(data, account: Self.withdrawalAccount)
        } else {
            _ = keychain.delete(Self.query(Self.withdrawalAccount))
        }
    }

    private enum ReadResult {
        case found(Data), absent, unavailable
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func read(_ account: String) -> ReadResult {
        var query = Self.query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return .absent }
        guard status == errSecSuccess, let data = item as? Data else { return .unavailable }
        return .found(data)
    }

    private func write(_ data: Data, account: String) -> Bool {
        let query = Self.query(account)
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: Self.accessibility]
        let status = keychain.update(query, attributes: attributes)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        let added = keychain.add(query.merging(attributes) { _, value in value })
        return (added == errSecDuplicateItem ? keychain.update(query, attributes: attributes) : added) == errSecSuccess
    }
}
