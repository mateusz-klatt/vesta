import Foundation

enum ServerFeature: String, Hashable, Codable, Sendable {
    case capabilities = "capabilities"
    case qrLogin = "qr_login"
    case deviceExchange = "device_exchange"
    case calendarInstances = "calendar_instances"
    case budgetNativeRead = "budget_native_read"
}

struct ServerFeatures: Equatable, Sendable {
    let authContract: Int
    let features: Set<ServerFeature>
    let qrOrigin: URL?
    let isLegacy: Bool
    var receiptDeviceTransactionSearch: Bool = false
    var receiptDeviceEvidence: Bool = false
    var receiptDeviceTransactionPickerV2: Bool = false
    var receiptDeviceGroupDetail: Bool = false
    var budgetDelegatedRead: Bool = false
    /// Whether the server confirmed Hestia contract 0.103.0 or later. Nil means the probe was inconclusive.
    var supportsAlarmMemberAccess: Bool?
    /// Whether the server confirmed contract 0.133.0 presence-only device exchange. Nil means not probed or inconclusive.
    var supportsPresenceOnlyDeviceExchange: Bool?
    /// Whether the 0.133.0 features answer advertised `device_token_renewal_retry: true`.
    var presenceOnlyRenewalRetry: Bool = false

    static let legacy = ServerFeatures(authContract: 0, features: [], qrOrigin: nil, isLegacy: true)

    func supports(_ feature: ServerFeature) -> Bool { !isLegacy && features.contains(feature) }

    var supportsDelegatedBudget: Bool {
        !isLegacy && supports(.deviceExchange) && supports(.budgetNativeRead) && budgetDelegatedRead
    }
}
