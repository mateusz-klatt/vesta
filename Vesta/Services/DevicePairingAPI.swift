import Foundation
import OpenAPIRuntime
import OpenAPIURLSession

/// Keep reading both expiry representations written by earlier Vesta builds.
enum DeviceTokenExpiry: Codable, Equatable, Sendable {
    case number(Double)
    case string(String)

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else {
            self = .string(try value.decode(String.self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        }
    }
}

struct ReceiptDeviceToken: Codable, Equatable, Sendable {
    let token: String
    let tokenID: String
    let expiresAt: DeviceTokenExpiry
}

enum DeviceTokenScope: String, Codable, Equatable, Sendable, APIResponseStringEnum {
    case receipts, device, unknown
}

struct ExchangedDeviceToken: Equatable, Sendable {
    let credential: ReceiptDeviceToken
    let scope: DeviceTokenScope
    let actor: String
    let owner: String
    let ownerKey: String
    let issuedPermissions: [String]
}

enum DeviceExchangeError: Error, Equatable {
    case http(status: Int, code: String?)
    case invalidSession

    var isRequestRejection: Bool {
        switch self {
        case .http(400, _), .http(411, _), .http(413, _), .http(415, _): true
        default: false
        }
    }

    var rejectedBeforeRotation: Bool {
        switch self {
        case .invalidSession, .http(401, _), .http(403, "budget_forbidden"), .http(409, "device_token_limit_reached"): true
        default: isRequestRejection
        }
    }
}

enum DeviceRevocationError: Error, Equatable {
    case http(status: Int, code: String?)
}

struct AuthDeviceTokenRequestWire: Codable, Hashable, Sendable {
    let deviceName: String
    let priorToken: String?
    /// From hestia 0.90.0. Nil omits the key so an older exchange stays unchanged.
    var presenceOptIn: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
        case priorToken = "prior_token"
        case presenceOptIn = "presence_opt_in"
    }
}

struct AuthDeviceTokenResultWire: Codable, Hashable, Sendable {
    let actor: String
    let expiresAt: String
    let issuedPermissions: [String]
    let owner: String
    let ownerKey: String
    let scope: DeviceTokenScope
    let token: String
    let tokenId: String

    enum CodingKeys: String, CodingKey {
        case actor
        case expiresAt = "expires_at"
        case issuedPermissions = "issued_permissions"
        case owner
        case ownerKey = "owner_key"
        case scope
        case token
        case tokenId = "token_id"
    }
}

protocol DevicePairingAPI: Sendable {
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken
    /// `presenceOptIn` asks hestia (0.90.0+) to add `presence.report` and enroll this device for the away alarm.
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool, contractVersion: String?) async throws -> ExchangedDeviceToken
    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws
}

extension DevicePairingAPI {
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        throw DeviceExchangeError.http(status: 501, code: nil)
    }

    /// A pairing API that predates the away alarm never requests presence.
    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool, contractVersion: String?) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken, presenceOptIn: presenceOptIn)
    }
}

enum DevicePairingError: Error {
    case deviceLimit
    case storage
    case receipts(ReceiptError)

    var message: LocalizedStringResource {
        switch self {
        case .deviceLimit: "hestia already has 5 paired devices. Remove one in hestia’s device list."
        case .storage: "Couldn’t update pairing on this iPhone. Try again while it’s unlocked."
        case .receipts(let error): error.message
        }
    }
}

struct GeneratedDevicePairingAPI: DevicePairingAPI {
    private static let session: URLSession = {
        let configuration = HTTPSession.configuration
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration, delegate: PairingRedirectDelegate(), delegateQueue: nil)
    }()

    private static let exchangeSession: URLSession = {
        let configuration = HTTPSession.featuresProbeConfiguration
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration, delegate: UnauthenticatedAuthDelegate(
            nonTrustDisposition: .cancelAuthenticationChallenge
        ), delegateQueue: nil)
    }()

    private let transport: URLSessionTransport
    private let exchangeTransport: URLSessionTransport

    init(session: URLSession? = nil) {
        transport = URLSessionTransport(configuration: .init(session: session ?? Self.session, httpBodyProcessingMode: .buffered))
        exchangeTransport = URLSessionTransport(configuration: .init(
            session: session ?? Self.exchangeSession, httpBodyProcessingMode: .buffered
        ))
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken, presenceOptIn: false)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool) async throws -> ExchangedDeviceToken {
        try await exchange(session: session, deviceName: deviceName, priorToken: priorToken,
                           presenceOptIn: presenceOptIn, contractVersion: nil)
    }

    func exchange(session: BoundSession, deviceName: String, priorToken: ReceiptDeviceToken?,
                  presenceOptIn: Bool, contractVersion: String?) async throws -> ExchangedDeviceToken {
        let contract = contractVersion ?? (presenceOptIn ? AlarmPresenceContract.version : nil)
        let client = Client(serverURL: session.origin, transport: exchangeTransport,
                            middlewares: [BearerAuthMiddleware(session: session, exchangeContractVersion: contract)])
        do {
            let result = try await client.exchangeNativeSession(body: .json(.init(
                deviceName: deviceName, priorToken: priorToken?.token,
                presenceOptIn: presenceOptIn ? true : nil
            ))).ok.body.json
            return ExchangedDeviceToken(
                credential: ReceiptDeviceToken(token: result.token, tokenID: result.tokenId, expiresAt: .string(result.expiresAt)),
                scope: result.scope,
                actor: result.actor, owner: result.owner, ownerKey: result.ownerKey, issuedPermissions: result.issuedPermissions
            )
        } catch let error as ClientError {
            throw error.underlyingError
        }
    }

    func revoke(_ token: ReceiptDeviceToken, server: URL) async throws {
        let client = makeClient(server: server, revoking: token)
        do {
            _ = try await client.revokeBudgetReceiptDevice(.init(body: .json(.init(tokenId: token.tokenID)))).ok
        } catch let error as ClientError {
            // The HTTP status settles revocation even if the legacy response body cannot be decoded.
            if error.response?.status.code == 200 { return }
            throw error.underlyingError
        }
    }

    private func makeClient(server: URL, revoking token: ReceiptDeviceToken? = nil) -> Client {
        Client(serverURL: server, transport: transport,
               middlewares: [BearerAuthMiddleware(revoking: token.map { (origin: server, credential: $0) })])
    }
}

/// A redirect could replay a device token outside its configured origin.
private final class PairingRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }

    #if VESTA_UAT
    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        UATTrust.disposition(for: challenge) ?? (.performDefaultHandling, nil)
    }
    #endif
}
