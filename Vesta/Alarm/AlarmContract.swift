import Foundation

/// hestia's away-alarm screen and push registration (#436, #441, contract 0.91.0).
/// Status, mode, and single-event ack take the actor's session and no contract header.
/// `POST`/`DELETE /api/alarm/push-token` require `X-Hestia-Contract-Version` ≥ 0.91.0.
/// The live `alarm` SSE frame is sent only to clients that negotiate ≥ 0.90.0.
enum AlarmContract {
    static let pushVersion = "0.91.0"
    static let pushRegistrationVersion = "0.102.0"
    static let liveEventVersion = "0.90.0"
    static let memberAccessProbeVersion = "0.103.0"
    static let eventsPageSize = 50
}

/// The alarm mode hestia reports. Future values degrade to `.unknown`.
enum AlarmMode: String, Codable, Hashable, Sendable, APIResponseStringEnum {
    case auto, armed, disarmed, unknown
}

/// A mode this iPhone may ask hestia for.
enum AlarmSettableMode: String, Codable, Hashable, Sendable, CaseIterable {
    case auto, armed, disarmed

    var mode: AlarmMode { AlarmMode(rawValue: rawValue) ?? .unknown }
}

/// The household summary hestia derives from its members' presence.
enum AlarmHousehold: String, Codable, Hashable, Sendable, APIResponseStringEnum {
    case empty, occupied, unknown
}

enum AlarmEventKind: String, Codable, Hashable, Sendable, APIResponseStringEnum {
    case door, motion, unknown
}

enum AlarmEventState: String, Codable, Hashable, Sendable, APIResponseStringEnum {
    case pending, fired, cancelled, unknown
}

struct AlarmMemberPresenceWire: Codable, Hashable, Sendable {
    let username: String
    let presence: PresenceState
}

struct AlarmEventRecordWire: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let node: Int
    let kind: AlarmEventKind
    let occurredAt: Double
    let state: AlarmEventState
    let ackedBy: String?
    let ackedAt: Double?
    let fireAt: Double?

    init(id: String, node: Int, kind: AlarmEventKind, occurredAt: Double, state: AlarmEventState,
         ackedBy: String?, ackedAt: Double?, fireAt: Double? = nil) {
        self.id = id
        self.node = node
        self.kind = kind
        self.occurredAt = occurredAt
        self.state = state
        self.ackedBy = ackedBy
        self.ackedAt = ackedAt
        self.fireAt = fireAt
    }

    enum CodingKeys: String, CodingKey {
        case id, node, kind, state
        case occurredAt = "occurred_at"
        case ackedBy = "acked_by"
        case ackedAt = "acked_at"
        case fireAt = "fire_at"
    }

    var isAcknowledged: Bool { ackedAt != nil || ackedBy != nil }
    /// hestia answers 409 for an event that has not fired.
    var canAcknowledge: Bool { state == .fired && !isAcknowledged }
    var occurredDate: Date { Date(timeIntervalSince1970: occurredAt) }

    /// hestia's history order, oldest first.
    func precedes(_ other: Self) -> Bool { (occurredAt, id) < (other.occurredAt, other.id) }

    /// Whether acknowledging everything through `boundary` covers this event, by hestia's rule.
    func isAcknowledged(through boundary: Self) -> Bool {
        guard canAcknowledge else { return false }
        if id == boundary.id { return true }
        guard precedes(boundary), let fireAt, let boundaryFireAt = boundary.fireAt else { return false }
        return fireAt <= boundaryFireAt
    }

    /// The reply to one acknowledgement has no `fire_at`.
    func keepingFireAt(of previous: Self) -> Self {
        .init(id: id, node: node, kind: kind, occurredAt: occurredAt, state: state, ackedBy: ackedBy, ackedAt: ackedAt,
              fireAt: fireAt ?? previous.fireAt)
    }
}

struct AlarmStatusWire: Codable, Hashable, Sendable {
    let mode: AlarmMode
    let modeSetBy: String?
    let modeSetAt: Double
    let effectiveArmed: Bool
    let household: AlarmHousehold
    let members: [AlarmMemberPresenceWire]
    let lastEvent: AlarmEventRecordWire?

    enum CodingKeys: String, CodingKey {
        case mode, household, members
        case modeSetBy = "mode_set_by"
        case modeSetAt = "mode_set_at"
        case effectiveArmed = "effective_armed"
        case lastEvent = "last_event"
    }
}

struct AlarmEventsPageWire: Codable, Hashable, Sendable {
    let events: [AlarmEventRecordWire]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case events
        case nextCursor = "next_cursor"
    }
}

struct AlarmModeRequestWire: Codable, Hashable, Sendable {
    let mode: AlarmSettableMode
}

struct AlarmModeResultWire: Codable, Hashable, Sendable {
    let ok: Bool
    let mode: AlarmMode
    let effectiveArmed: Bool
    let household: AlarmHousehold

    enum CodingKeys: String, CodingKey {
        case ok, mode, household
        case effectiveArmed = "effective_armed"
    }
}

struct AlarmAckRequestWire: Codable, Hashable, Sendable {
    let id: String
}

struct AlarmAckResultWire: Codable, Hashable, Sendable {
    let ok: Bool
    let event: AlarmEventRecordWire
}

struct AlarmOkWire: Codable, Hashable, Sendable {
    let ok: Bool
}

/// The APNs branch of hestia's `AlarmPushRegisterRequest` (the FCM branch is Android's).
struct AlarmPushRegisterRequestWire: Codable, Hashable, Sendable {
    let deviceInstallId: String
    let provider: String
    let token: String
    let env: String
    let registrationId: String?

    enum CodingKeys: String, CodingKey {
        case provider, token, env
        case deviceInstallId = "device_install_id"
        case registrationId = "registration_id"
    }
}

struct AlarmPushUnregisterRequestWire: Codable, Hashable, Sendable {
    let deviceInstallId: String
    let registrationId: String?

    enum CodingKeys: String, CodingKey {
        case deviceInstallId = "device_install_id"
        case registrationId = "registration_id"
    }
}

/// How an alarm request failed, mapped before generated decoding.
enum AlarmAPIError: Error, Equatable {
    /// No alarm surface on this hestia (older server, 404, or an unsupported contract).
    case unavailable
    /// The server rejected the 0.102.0 registration shape before writing it.
    case pushRegistrationUnsupported
    /// An empty push 404 needs an independent version check before it can disable alerts.
    case missingPushRoute
    /// The server no longer serves the negotiated bulk acknowledgement route.
    case ackAllUnsupported
    /// The session ended (401).
    case unauthorized
    /// hestia refused the operation (403).
    case forbidden
    /// The acknowledged event no longer exists (404 on ack).
    case notFound
    /// hestia refused the change in its current state (409).
    case conflict
    case rateLimited(retryAfter: TimeInterval?)
    /// hestia rejected the body (400). Resending it cannot succeed.
    case rejected
    /// A transient failure: transport, a 5xx, or an unexpected response.
    case transient
}

/// The origin and session bearer one alarm request is bound to.
struct AlarmSessionTarget: Equatable, Sendable {
    let origin: URL
    let token: String
    var sessionID: UUID? = nil
}

/// One APNs registration for this installation.
struct AlarmPushRegistration: Equatable, Sendable {
    enum Environment: String, Sendable {
        case sandbox, production
    }

    let installID: String
    let token: String
    let environment: Environment
    var registrationID: String? = nil
}

protocol AlarmAPI: Sendable {
    func alarmStatus(at target: AlarmSessionTarget) async throws -> AlarmStatusWire
    func alarmEvents(cursor: String?, limit: Int, at target: AlarmSessionTarget) async throws -> AlarmEventsPageWire
    func setAlarmMode(_ mode: AlarmSettableMode, at target: AlarmSessionTarget) async throws -> AlarmModeResultWire
    func acknowledgeAlarmEvent(id: String, at target: AlarmSessionTarget) async throws -> AlarmEventRecordWire
    /// The number of events hestia acknowledged.
    func acknowledgeAllAlarmEvents(through id: String, at target: AlarmSessionTarget) async throws -> Int
}

extension AlarmAPI {
    func acknowledgeAllAlarmEvents(through id: String, at target: AlarmSessionTarget) async throws -> Int {
        throw AlarmAPIError.ackAllUnsupported
    }
}

protocol AlarmPushAPI: Sendable {
    func registerAlarmPush(_ registration: AlarmPushRegistration, at target: AlarmSessionTarget) async throws
    func unregisterAlarmPush(installID: String, registrationID: String?, at target: AlarmSessionTarget) async throws
}
