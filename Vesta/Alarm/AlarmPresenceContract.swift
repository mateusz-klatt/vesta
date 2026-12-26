import Foundation

/// hestia's away-alarm presence report (#436, contract 0.91.0).
/// `POST /api/alarm/presence` takes no contract header; the device exchange
/// accepts `presence_opt_in` only from 0.90.0.
enum AlarmPresenceContract {
    static let path = "/api/alarm/presence"
    /// The device-exchange contract that may carry `presence_opt_in`.
    static let version = "0.90.0"
    /// Region radius around the device-only home location, in meters.
    static let homeRadius: Double = 150
    /// Upper bound on server-supplied `Retry-After` delays for presence reports.
    static let maximumRetryAfter: TimeInterval = 300
}

/// The only states this iPhone ever reports. Coordinates never leave the device.
enum ReportedPresence: String, Codable, Hashable, Sendable {
    case home, away
}

/// A presence state read from hestia. Future values degrade to `.unknown`.
enum PresenceState: String, Codable, Hashable, Sendable, APIResponseStringEnum {
    case home, away, unknown
}

struct AlarmPresenceRequestWire: Codable, Hashable, Sendable {
    let state: ReportedPresence
}

struct AlarmPresenceResultWire: Codable, Hashable, Sendable {
    let ok: Bool
    let deviceId: String
    let state: PresenceState
    let reportedAt: Double
    let effectiveArmed: Bool

    enum CodingKeys: String, CodingKey {
        case ok, state
        case deviceId = "device_id"
        case reportedAt = "reported_at"
        case effectiveArmed = "effective_armed"
    }
}

/// How a presence report failed, mapped before generated decoding.
enum PresenceReportFailure: Error, Equatable {
    /// The device token cannot report presence (revoked, rejected, or bound to another server).
    case unauthorized
    /// hestia returned `device_token_invalid` (for example an unused renewal successor after a lost reply).
    case invalid
    /// hestia takes no reports from this device, for example because a manager removed it.
    case forbidden
    /// The device token has ended. Rotating it is impossible: only a fresh one can report again.
    case expired
    /// hestia rejected the body. Resending the same body cannot succeed.
    case rejected
    /// A transient failure. `delay` is the server's Retry-After, when it sent one.
    case retryable(delay: TimeInterval?)
}

/// The origin and device credential a single report is bound to.
struct PresenceReportTarget: Equatable, Sendable {
    let origin: URL
    let credential: ReceiptDeviceToken
}

protocol PresenceReportingAPI: Sendable {
    func reportPresence(
        _ state: ReportedPresence, to target: PresenceReportTarget, timeout: TimeInterval
    ) async throws -> AlarmPresenceResultWire
}

extension PresenceReportingAPI {
    func reportPresence(_ state: ReportedPresence, to target: PresenceReportTarget) async throws -> AlarmPresenceResultWire {
        try await reportPresence(state, to: target, timeout: HTTPSession.presenceReportTimeout(forAttempt: 0))
    }
}

enum PresenceWithdrawalContract {
    static let version = "0.101.0"
    static let operationID = "withdrawAlarmPresence"
    static let maximumRetryDelay: TimeInterval = 300

    static func retryDelay(_ delay: TimeInterval?) -> TimeInterval? {
        guard let delay, delay.isFinite, delay > 0 else { return nil }
        return min(delay, maximumRetryDelay)
    }
}

struct PresenceWithdrawalResult: Decodable, Sendable {
    let ok: Bool
    let withdrawn: Bool
    let tokenRevoked: Bool
    let issuedPermissions: [String]

    enum CodingKeys: String, CodingKey {
        case ok, withdrawn
        case tokenRevoked = "token_revoked"
        case issuedPermissions = "issued_permissions"
    }
}

enum PresenceWithdrawalFailure: Error, Equatable {
    case unavailable
    case revoked
    case expired
    case invalid
    case retryable(delay: TimeInterval?)
}

protocol PresenceWithdrawingAPI: Sendable {
    func withdrawPresence(from target: PresenceReportTarget) async throws -> PresenceWithdrawalResult
}
