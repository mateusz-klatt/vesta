import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Preserve feature fields outside of the generated payload.
actor AuthFeaturesMetadata: ClientMiddleware {
    private(set) var origin: URL?
    private(set) var receiptDeviceGroupDetail: Bool?
    private(set) var hasAlarmContractFlags: Bool?
    private(set) var deviceTokenRenewalRetry: Bool?
    private(set) var deviceTokenPresenceOnly: Bool?

    private struct Payload: Decodable {
        let qrOrigin: String?
        let receiptDeviceGroupDetail: Bool?
        let hasAlarmContractFlags: Bool?
        let deviceTokenRenewalRetry: Bool?
        let deviceTokenPresenceOnly: Bool?

        private enum CodingKeys: String, CodingKey {
            case qrOrigin = "qr_origin"
            case receiptDeviceTransactionSearch = "receipt_device_transaction_search"
            case receiptDeviceEvidence = "receipt_device_evidence"
            case receiptDeviceGroupDetail = "receipt_device_group_detail"
            case budgetDelegatedRead = "budget_delegated_read"
            case budgetNativeEdit = "budget_native_edit"
            case deviceTokenRenewalRetry = "device_token_renewal_retry"
            case deviceTokenPresenceOnly = "device_token_presence_only"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            qrOrigin = try values.decode(String?.self, forKey: .qrOrigin)
            receiptDeviceGroupDetail = try? values.decode(Bool.self, forKey: .receiptDeviceGroupDetail)
            deviceTokenRenewalRetry = try? values.decode(Bool.self, forKey: .deviceTokenRenewalRetry)
            deviceTokenPresenceOnly = try? values.decode(Bool.self, forKey: .deviceTokenPresenceOnly)
            let versionedFlags: [CodingKeys] = [
                .receiptDeviceTransactionSearch, .receiptDeviceEvidence, .receiptDeviceGroupDetail,
                .budgetDelegatedRead, .budgetNativeEdit,
            ]
            if versionedFlags.allSatisfy({ !values.contains($0) }) {
                hasAlarmContractFlags = false
            } else if versionedFlags.allSatisfy({ (try? values.decode(Bool.self, forKey: $0)) != nil }) {
                hasAlarmContractFlags = true
            } else {
                hasAlarmContractFlags = nil
            }
        }
    }

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, body) = try await next(request, body, baseURL)
        guard operationID == Operations.AuthFeatures.id, response.status == .ok, let body else { return (response, body) }
        let data = try await Data(collecting: body, upTo: .max)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        origin = payload.qrOrigin.flatMap { QRLoginPayload.canonicalOrigin($0[...]) }
        receiptDeviceGroupDetail = payload.receiptDeviceGroupDetail
        hasAlarmContractFlags = payload.hasAlarmContractFlags
        deviceTokenRenewalRetry = payload.deviceTokenRenewalRetry
        deviceTokenPresenceOnly = payload.deviceTokenPresenceOnly
        return (response, HTTPBody(data))
    }
}

enum DelegatedBudgetContract {
    static let version = "0.87.0"
}

enum DeviceRenewalContract {
    static let version = "0.126.0"
}

enum PresenceOnlyExchangeContract {
    static let version = "0.133.0"
}

extension Components.Schemas.AuthFeatures {
    func serverFeatures(qrOrigin: URL?, contractVersion: String) -> ServerFeatures {
        guard authContract >= 2 else { return .legacy }
        let parsedFeatures = Set(features.compactMap(ServerFeature.init(rawValue:)))
        return ServerFeatures(
            authContract: authContract,
            features: parsedFeatures,
            qrOrigin: qrOrigin,
            isLegacy: false,
            receiptDeviceTransactionSearch: receiptDeviceTransactionSearch == true,
            receiptDeviceEvidence: contractVersion != ReceiptTransactionSearchContract.version && receiptDeviceEvidence == true,
            receiptDeviceTransactionPickerV2: contractVersion == ReceiptTransactionSearchContract.pickerV2Version
                && receiptDeviceTransactionSearch == true,
            budgetDelegatedRead: contractVersion == DelegatedBudgetContract.version
                && parsedFeatures.contains(.deviceExchange)
                && parsedFeatures.contains(.budgetNativeRead)
                && budgetDelegatedRead == true
        )
    }
}

struct MeCapabilitiesWire: Codable, Hashable, Sendable {
    private let user: String?
    private let actorTag: String?
    private let installationPermissions: [String]
    private let ownBudget: Components.Schemas.OwnBudgetCapabilities?
    private let delegatedReceipts: Components.Schemas.DelegatedReceiptCapabilities?
    private let delegatedBudget: Components.Schemas.DelegatedBudgetCapabilities?
    private let householdAvailable: Bool

    private enum CodingKeys: String, CodingKey {
        case user
        case actorTag = "actor_tag"
        case installationPermissions = "installation_permissions"
        case ownBudget = "own_budget"
        case delegatedReceipts = "delegated_receipts"
        case delegatedBudget = "delegated_budget"
        case householdAvailable = "household_available"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        user = try values.decode(String?.self, forKey: .user)
        actorTag = try values.decode(String?.self, forKey: .actorTag)
        installationPermissions = try values.decode([String].self, forKey: .installationPermissions)
        ownBudget = try values.decode(Components.Schemas.OwnBudgetCapabilities?.self, forKey: .ownBudget)
        delegatedReceipts = try values.decode(Components.Schemas.DelegatedReceiptCapabilities?.self, forKey: .delegatedReceipts)
        delegatedBudget = try values.decodeIfPresent(
            Components.Schemas.DelegatedBudgetCapabilities.self, forKey: .delegatedBudget
        )
        householdAvailable = try values.decode(Bool.self, forKey: .householdAvailable)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(user, forKey: .user)
        try values.encode(actorTag, forKey: .actorTag)
        try values.encode(installationPermissions, forKey: .installationPermissions)
        try values.encode(ownBudget, forKey: .ownBudget)
        try values.encode(delegatedReceipts, forKey: .delegatedReceipts)
        try values.encodeIfPresent(delegatedBudget, forKey: .delegatedBudget)
        try values.encode(householdAvailable, forKey: .householdAvailable)
    }

    var capabilities: Capabilities {
        Capabilities(
            user: user,
            installation: Self.knownPermissions(installationPermissions),
            ownBudget: ownBudget.map {
                Capabilities.OwnBudget(
                    permissions: Self.knownPermissions($0.permissions),
                    canView: $0.canView,
                    canUseReceipts: $0.canUseReceipts,
                    canManageDevices: $0.canManageDevices
                )
            },
            delegatedReceipts: delegatedReceipts.map {
                Capabilities.DelegatedReceipts(permissions: Self.knownPermissions($0.permissions), canUse: $0.canUse)
            },
            delegatedBudget: delegatedBudget.map {
                Capabilities.DelegatedBudget(
                    permissions: Self.knownPermissions($0.permissions),
                    canView: $0.canView,
                    canUseReceipts: $0.canUseReceipts
                )
            },
            householdAvailable: householdAvailable,
            isAuthOff: user == nil
        )
    }

    private static func knownPermissions(_ permissions: [String]) -> Set<Permission> {
        Set(permissions.compactMap(Permission.init(rawValue:)))
    }
}
