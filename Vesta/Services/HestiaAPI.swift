import Foundation

struct AlarmAccessCheck: Equatable, Sendable {
    let capabilities: Capabilities
    let supportsAlarmMemberAccess: Bool?
}

struct PresenceOnlyExchangeSupport: Equatable, Sendable {
    let supported: Bool
    let renewalRetry: Bool
}

/// The hestia operations the app needs. Abstracted so `AppState` can be unit-
/// tested against a mock (the real implementation is ``APIClient``).
protocol HestiaAPI: Sendable {
    func whoami() async throws -> Components.Schemas.WhoAmI
    func probeFeatures(on origin: URL) async throws -> ServerFeatures
    func capabilities(on origin: URL, features: ServerFeatures) async throws -> Capabilities
    func probeAlarmAccess(on origin: URL) async throws -> AlarmAccessCheck?
    func probeDeviceTokenRenewalRetry(on origin: URL) async -> Bool
    /// Probes contract 0.133.0 for presence-only device exchange. Returns `nil` on a transient failure.
    func probePresenceOnlyDeviceExchange(on origin: URL) async -> PresenceOnlyExchangeSupport?
    func verifyLegacySession(_ session: BoundSession, features: ServerFeatures) async throws -> Capabilities
    func discovery() async throws -> Components.Schemas.Discovery
    @discardableResult
    func login(user: String, password: String, on origin: URL) async throws -> Components.Schemas.LoginSuccess
    @discardableResult
    func remoteLogout(token: String, origin: URL) async -> LogoutOutcome
    func setSwitch(node: Int, on: Bool, endpoint: Int?) async throws
    func setCover(node: Int, value: Int) async throws
    /// Run a house-wide scene. `value` is the wire position (0–99) for `blindsSet`
    /// (whole-home blind slider); the valueless sweeps (lights/blinds up-down) pass nil.
    func scene(_ op: Components.Schemas.SceneRequest.OpPayload, value: Int?) async throws
    func setThermostat(node: Int, celsius: Int) async throws
    func setThermostatPower(node: Int, on: Bool) async throws
    func sendIR(file: String, button: String) async throws
}

extension HestiaAPI {
    func probeDeviceTokenRenewalRetry(on origin: URL) async -> Bool { false }
    func probePresenceOnlyDeviceExchange(on origin: URL) async -> PresenceOnlyExchangeSupport? {
        .init(supported: false, renewalRetry: false)
    }

    /// Convenience for the valueless sweeps (lights on/off, blinds up/down).
    func scene(_ op: Components.Schemas.SceneRequest.OpPayload) async throws {
        try await scene(op, value: nil)
    }
}
