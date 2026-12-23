import Foundation

/// hestia's presence-device management (#453, contract 0.94.0): the enrollments in the away-alarm
/// quorum, and removing one. The pinned spec does not carry these routes, so both are a hand-written
/// client seam. They take the manager session and require the contract header.
enum AlarmDevicesContract {
    static let version = "0.94.0"
    /// The list since hestia #541 also says until when a pairing is valid. An older hestia refuses this number.
    static let listVersion = "0.107.0"
    static let listPath = "/api/alarm/devices"
    static let unenrollPath = "/api/alarm/devices/unenroll"
    static let listOperationID = "listAlarmDevices"
    static let unenrollOperationID = "unenrollAlarmDevice"
}

/// The platform of a device's alarm push registration. Future values degrade to `.unknown`.
enum AlarmDevicePlatform: String, Codable, Hashable, Sendable, APIResponseStringEnum {
    case ios, android, unknown
}

/// One enrolled device. Keys this build does not show (`enrolled_at`) and future keys are ignored.
struct AlarmDeviceWire: Decodable, Hashable, Sendable, Identifiable {
    let deviceId: String
    let username: String
    let deviceName: String
    /// Nil when hestia has no push registration for this device, which is normal.
    let platform: AlarmDevicePlatform?
    /// Nil until the device reports for the first time.
    let state: PresenceState?
    let lastSeenAt: Double?
    /// hestia left the device out of the quorum because it has been silent for too long.
    let silent: Bool
    /// From then on the device reports only with a new pairing: using this one doesn't extend it. Nil from an older hestia.
    var credentialEndsAt: Double?
    /// That moment is near or past. Nil from an older hestia.
    var credentialEnding: Bool?

    enum CodingKeys: String, CodingKey {
        case username, platform, state, silent
        case credentialEndsAt = "credential_ends_at"
        case credentialEnding = "credential_ending"
        case deviceId = "device_id"
        case deviceName = "device_name"
        case lastSeenAt = "last_seen_at"
    }

    var id: String { deviceId }
    var lastSeenDate: Date? { lastSeenAt.map { Date(timeIntervalSince1970: $0) } }
    var pairingEndDate: Date? { credentialEndsAt.map { Date(timeIntervalSince1970: $0) } }
    var needsNewPairing: Bool { credentialEnding == true }
}

struct AlarmDevicesListWire: Decodable, Hashable, Sendable {
    let devices: [AlarmDeviceWire]
}

struct AlarmDeviceUnenrollRequestWire: Encodable, Hashable, Sendable {
    let deviceId: String

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
    }
}

struct AlarmDeviceUnenrollResultWire: Decodable, Hashable, Sendable {
    /// Removing the last device reported home can arm the alarm at once.
    let effectiveArmed: Bool

    enum CodingKeys: String, CodingKey {
        case effectiveArmed = "effective_armed"
    }
}

protocol AlarmDevicesAPI: Sendable {
    func alarmDevices(at target: AlarmSessionTarget) async throws -> [AlarmDeviceWire]
    func unenrollAlarmDevice(id: String, at target: AlarmSessionTarget) async throws -> AlarmDeviceUnenrollResultWire
}
