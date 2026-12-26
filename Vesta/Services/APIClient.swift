import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession

/// A connection/usage error mapped to human, App-Store-friendly copy. The raw
/// description is kept only in ``technical`` (shown behind a disclosure / logs),
/// never surfaced as the primary message.
enum APIError: LocalizedError, Equatable {
    case unauthorized
    case loginFailed
    case forbidden
    case serverNotFound
    case timedOut
    case offline
    case tls
    case cannotConnect
    case credentialStorage
    case http(Int)
    /// hestia refused one command, for example for a device that an admin marked as inactive.
    case commandRefused
    case unexpected(String)

    var title: LocalizedStringResource {
        switch self {
        case .unauthorized, .loginFailed: "Sign-in required"
        case .forbidden: "Not allowed"
        case .serverNotFound: "Server not found"
        case .timedOut: "Server didn’t respond"
        case .offline: "No internet connection"
        case .tls: "Secure connection problem"
        case .cannotConnect: "Couldn’t reach server"
        case .http, .commandRefused: "Server error"
        case .credentialStorage, .unexpected: "Couldn’t connect"
        }
    }

    var message: LocalizedStringResource {
        switch self {
        case .unauthorized: "Enter your username and password."
        case .loginFailed: "Hestia could not sign you in. Check your username and password."
        case .forbidden: "You don’t have permission to use this feature."
        case .serverNotFound: "Check the server address and try again."
        case .timedOut: "The server took too long to answer. Check Wi-Fi, VPN, or the server."
        case .offline: "Your iPhone appears to be offline."
        case .tls: "The server’s certificate could not be verified."
        case .cannotConnect: "Check the address and that the server is running."
        case .credentialStorage: DevicePairingError.storage.message
        case .http(let code): "The server returned an error (\(code))."
        case .commandRefused: "The server refused the change."
        case .unexpected: "Check the address and try again."
        }
    }

    var technical: String? {
        if case .unexpected(let detail) = self { return detail }
        return nil
    }

    var errorDescription: String? { String(localized: message) }

    static func isCancellation(_ error: any Error) -> Bool {
        if let clientError = error as? ClientError { return isCancellation(clientError.underlyingError) }
        return error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    static func wrap(_ error: any Error) -> APIError {
        if let api = error as? APIError { return api }
        // The generated client wraps transport failures in ClientError.
        if let clientError = error as? ClientError { return wrap(clientError.underlyingError) }
        if (error as? SessionKeychainError) == .locked { return .credentialStorage }
        if case .storage = error as? DevicePairingError { return .credentialStorage }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .dnsLookupFailed: return .serverNotFound
            case .timedOut: return .timedOut
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return .offline
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot: return .tls
            case .cannotConnectToHost, .cannotLoadFromNetwork: return .cannotConnect
            default: return .unexpected(urlError.localizedDescription)
            }
        }
        return .unexpected(error.localizedDescription)
    }
}

/// Typed hestia client built on the generated `Client` (from `Vesta/openapi.json`).
/// Each generated client holds the origin and credentials captured for one request.
actor APIClient: HestiaAPI {
    private let backendURLStore: BackendURLStore
    private let sessionStore: CredentialSessionStore?
    private let receiptPairing: ReceiptPairing?
    let transport: any ClientTransport
    let presenceTransport: @Sendable (TimeInterval) -> any ClientTransport
    private let probeTransport: any ClientTransport
    private let budgetScopeOverride: ReceiptSessionScope?
    let budgetEnabled: @Sendable () -> Bool
    let receiptReviewEnabled: @Sendable () -> Bool

    // The streaming transport installs its own task delegate. Use the session's
    // redirect delegate for generated REST requests.
    init(transport: (any ClientTransport)? = nil,
         presenceTransport: (@Sendable (TimeInterval) -> any ClientTransport)? = nil,
         receiptPairing: ReceiptPairing? = nil,
         sessionStore: CredentialSessionStore? = nil,
         budgetEnabled: @escaping @Sendable () -> Bool = { AppConfig.nativeBudgetEnabledForBuild },
         receiptReviewEnabled: @escaping @Sendable () -> Bool = { AppConfig.receiptReviewEnabledForBuild },
         budgetScopeOverride: ReceiptSessionScope? = nil) {
        self.transport = transport ?? URLSessionTransport(
            configuration: .init(session: HTTPSession.shared, httpBodyProcessingMode: .buffered))
        if let presenceTransport {
            self.presenceTransport = presenceTransport
        } else if let transport {
            self.presenceTransport = { _ in transport }
        } else {
            self.presenceTransport = { timeout in
                URLSessionTransport(
                    configuration: .init(session: HTTPSession.presenceReportSession(for: timeout),
                                         httpBodyProcessingMode: .buffered))
            }
        }
        probeTransport = transport ?? URLSessionTransport(
            configuration: .init(session: HTTPSession.featuresProbe, httpBodyProcessingMode: .buffered))
        backendURLStore = sessionStore?.backendURLStore ?? .shared
        self.sessionStore = sessionStore
        self.receiptPairing = receiptPairing
        self.budgetEnabled = budgetEnabled
        self.receiptReviewEnabled = receiptReviewEnabled
        self.budgetScopeOverride = budgetScopeOverride
    }

    private func makeClient(on origin: URL, session: BoundSession?) -> Client {
        Client(
            serverURL: origin,
            transport: transport,
            middlewares: [
                BearerAuthMiddleware(session: session, receiptPairing: receiptPairing, budgetEnabled: budgetEnabled,
                                    receiptReviewEnabled: receiptReviewEnabled),
                ExplicitNullsMiddleware(),
            ]
        )
    }

    func requestClient(on origin: URL? = nil) -> Client {
        let session = sessionStore?.currentSnapshot()
        return makeClient(on: origin ?? session?.origin ?? backendURLStore.currentEffectiveURL(), session: session)
    }

    func currentBudgetScope() async -> ReceiptSessionScope? {
        guard let session = sessionStore?.currentSnapshot(),
              let device = await receiptPairing?.nativeBudgetCredential(for: session.origin, session: session) else { return nil }
        let current = ReceiptSessionScope(
            origin: session.origin, actor: session.actor, ownerKey: device.ownerKey, credential: device.credential
        )
        if let budgetScopeOverride { return budgetScopeOverride == current ? current : nil }
        return current
    }

    func bindBudgetScope(_ scope: ReceiptSessionScope) -> any BudgetAPI {
        APIClient(
            transport: transport, presenceTransport: presenceTransport, receiptPairing: receiptPairing, sessionStore: sessionStore,
            budgetEnabled: budgetEnabled, receiptReviewEnabled: receiptReviewEnabled, budgetScopeOverride: scope
        )
    }

    func isCurrentBudgetScope(_ scope: ReceiptSessionScope) async -> Bool {
        await currentBudgetScope() == scope
    }

    func requestReceiptClient(scope: ReceiptSessionScope?) -> Client {
        guard let scope else { return requestClient() }
        return Client(
            serverURL: scope.origin,
            transport: transport,
            middlewares: [
                ExplicitNullsMiddleware(),
                BearerAuthMiddleware(session: sessionStore?.currentSnapshot(), receiptPairing: receiptPairing,
                                     receiptScope: scope, budgetEnabled: budgetEnabled,
                                     receiptReviewEnabled: receiptReviewEnabled),
            ]
        )
    }

    func requestReceiptReviewClient(
        scope: ReceiptSessionScope, requiresMatch: Bool, transactionPicker: Bool, requiresEvidence: Bool,
        listFilter: ReceiptReviewListFilter?, contract: ReceiptReviewContract
    ) -> Client {
        Client(
            serverURL: scope.origin,
            transport: transport,
            middlewares: [
                ExplicitNullsMiddleware(preserveStoredReceiptFields: true),
                BearerAuthMiddleware(session: sessionStore?.currentSnapshot(), receiptPairing: receiptPairing,
                                     receiptScope: scope, budgetEnabled: budgetEnabled,
                                     receiptReviewEnabled: receiptReviewEnabled, reviewScoped: true,
                                     reviewRequiresMatch: requiresMatch, reviewTransactionPicker: transactionPicker,
                                     reviewEvidence: requiresEvidence, reviewListFilter: listFilter, reviewContract: contract),
            ]
        )
    }

    func currentReceiptReviewScope(
        requiresMatch: Bool = false, transactionPicker: Bool = false,
        transactionPickerV2: Bool = false, requiresEvidence: Bool = false, requiresGroupDetail: Bool = false
    ) async -> ReceiptSessionScope? {
        guard receiptReviewEnabled(), let session = sessionStore?.currentSnapshot(),
              let device = await receiptPairing?.receiptReviewCredential(
                for: session.origin, session: session, enabled: true, requiresMatch: requiresMatch,
                requiresTransactionSearch: transactionPicker, requiresTransactionPickerV2: transactionPickerV2,
                requiresEvidence: requiresEvidence, requiresGroupDetail: requiresGroupDetail
              ), session == sessionStore?.currentSnapshot(), !Task.isCancelled else { return nil }
        return ReceiptSessionScope(
            origin: session.origin, actor: session.actor, ownerKey: device.ownerKey, credential: device.credential
        )
    }

    func receiptGroupDetail(id: String, scope: ReceiptSessionScope) async throws -> ReceiptDeviceGroupDetail {
        guard ReceiptDeviceGroupContract.isGroupID(id) else { throw ReceiptError.notFound }
        guard let session = sessionStore?.currentSnapshot(),
              await currentReceiptReviewScope(requiresGroupDetail: true) == scope,
              session == sessionStore?.currentSnapshot() else { throw CancellationError() }

        var request = HTTPRequest(method: .get, scheme: nil, authority: nil,
                                  path: ReceiptDeviceGroupContract.path + "?group_id=" + id)
        request.headerFields[.accept] = "application/json"
        request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!] = ReceiptDeviceGroupContract.version
        let middleware = BearerAuthMiddleware(
            session: session, receiptPairing: receiptPairing, receiptScope: scope, budgetEnabled: budgetEnabled,
            receiptReviewEnabled: receiptReviewEnabled, reviewScoped: true
        )
        let operation = ReceiptDeviceGroupContract.operationID
        let (_, body) = try await middleware.intercept(
            request, body: nil, baseURL: scope.origin, operationID: operation
        ) { [transport] request, body, origin in
            try await transport.send(request, body: body, baseURL: origin, operationID: operation)
        }
        try Task.checkCancellation()
        guard session == sessionStore?.currentSnapshot() else { throw CancellationError() }
        guard let body else { throw ReceiptError.api(.unexpected("Missing receipt group response")) }
        let data = try await Data(collecting: body, upTo: 1_048_576)
        guard session == sessionStore?.currentSnapshot(),
              await currentReceiptReviewScope(requiresGroupDetail: true) == scope,
              session == sessionStore?.currentSnapshot() else { throw CancellationError() }
        do {
            return try JSONDecoder().decode(ReceiptDeviceGroupDetail.self, from: data)
        } catch {
            throw ReceiptError.api(.unexpected("Invalid receipt group response"))
        }
    }

    func whoami() async throws -> Components.Schemas.WhoAmI {
        try await whoami(using: requestClient())
    }

    private func whoami(using client: Client) async throws -> Components.Schemas.WhoAmI {
        do {
            switch try await client.whoami(.init()) {
            case .ok(let ok): return try ok.body.json
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    func probeFeatures(on origin: URL) async throws -> ServerFeatures {
        try Task.checkCancellation()
        guard origin.user == nil, origin.password == nil else { throw URLError(.badURL) }
        let versions = [ReceiptTransactionSearchContract.pickerV2Version, ReceiptDeviceEvidenceContract.version,
                        ReceiptTransactionSearchContract.version]
        var features = ServerFeatures.legacy
        // Hestia omits both receipt flags when a newer contract header is unsupported.
        // A false advertisement is definitive, just like a true advertisement.
        for version in versions {
            let probe: FeaturesProbe
            do {
                probe = try await probeFeatures(on: origin, version: version)
            } catch is APIError where !features.isLegacy {
                // An older version already answered.
                break
            }
            guard !probe.features.isLegacy else { break }
            features = probe.features
            if probe.hasReceiptAdvertisement || !features.supports(.deviceExchange) { break }
        }
        // Keep the existing receipt negotiation usable when the optional group probe fails.
        if receiptReviewEnabled(), features.supports(.deviceExchange),
           features.receiptDeviceTransactionSearch || features.receiptDeviceEvidence {
            do {
                let groupProbe = try await probeFeatures(on: origin, version: ReceiptDeviceGroupContract.version)
                try Task.checkCancellation()
                features.receiptDeviceGroupDetail = groupProbe.features.receiptDeviceGroupDetail
            } catch {
                if APIError.isCancellation(error) { throw CancellationError() }
            }
        }
        // Keep the base budget/receipt features usable when the optional 0.87.0 probe fails.
        if budgetEnabled(), features.supports(.deviceExchange), features.supports(.budgetNativeRead) {
            do {
                let delegatedProbe = try await probeFeatures(on: origin, version: DelegatedBudgetContract.version)
                try Task.checkCancellation()
                if !delegatedProbe.features.isLegacy {
                    features.budgetDelegatedRead = delegatedProbe.features.budgetDelegatedRead
                }
            } catch {
                if APIError.isCancellation(error) { throw CancellationError() }
            }
        }
        // Receipt and budget features keep the results of their own versioned probes.
        if features.supports(.capabilities) {
            do {
                let alarmProbe = try await probeFeatures(on: origin, version: AlarmContract.memberAccessProbeVersion)
                try Task.checkCancellation()
                features.supportsAlarmMemberAccess = alarmProbe.hasAlarmContractFlags
            } catch {
                if APIError.isCancellation(error) { throw CancellationError() }
            }
        }
        return features
    }

    /// Quiet alarm-only permission check: one features probe and one capabilities read.
    /// Returns nil when the server does not settle alarm permissions.
    func probeAlarmAccess(on origin: URL) async throws -> AlarmAccessCheck? {
        try Task.checkCancellation()
        guard origin.user == nil, origin.password == nil else { throw URLError(.badURL) }
        let probe = try await probeFeatures(on: origin, version: AlarmContract.memberAccessProbeVersion)
        try Task.checkCancellation()
        guard !probe.features.isLegacy, probe.features.supports(.capabilities) else { return nil }
        var features = probe.features
        features.supportsAlarmMemberAccess = probe.hasAlarmContractFlags
        let resolved = try await capabilities(using: requestClient(on: origin), features: features)
        try Task.checkCancellation()
        return AlarmAccessCheck(capabilities: resolved, supportsAlarmMemberAccess: probe.hasAlarmContractFlags)
    }

    func probeLegacyAlarmPushSupport(on origin: URL) async throws -> Bool? {
        try await probeFeatures(on: origin, version: AlarmContract.pushVersion).hasAlarmContractFlags
    }

    func probeDeviceTokenRenewalRetry(on origin: URL) async -> Bool {
        guard origin.user == nil, origin.password == nil else { return false }
        guard let probe = try? await probeFeatures(on: origin, version: DeviceRenewalContract.version) else {
            return false
        }
        return !probe.features.isLegacy
            && probe.features.supports(.capabilities)
            && probe.features.supports(.deviceExchange)
            && probe.deviceTokenRenewalRetry == true
    }

    func probePresenceOnlyDeviceExchange(on origin: URL) async -> PresenceOnlyExchangeSupport? {
        guard origin.user == nil, origin.password == nil else {
            return .init(supported: false, renewalRetry: false)
        }
        let probe: FeaturesProbe
        do {
            probe = try await probeFeatures(on: origin, version: PresenceOnlyExchangeContract.version)
        } catch {
            return nil
        }
        guard !probe.features.isLegacy,
              probe.features.supports(.capabilities),
              probe.features.supports(.deviceExchange),
              probe.deviceTokenPresenceOnly == true else {
            return .init(supported: false, renewalRetry: false)
        }
        return .init(supported: true, renewalRetry: probe.deviceTokenRenewalRetry == true)
    }

    private typealias FeaturesProbe = (features: ServerFeatures, hasReceiptAdvertisement: Bool,
                                       hasAlarmContractFlags: Bool?, deviceTokenRenewalRetry: Bool?,
                                       deviceTokenPresenceOnly: Bool?)

    /// `.legacy` only for an answer an old hestia gives: no such route, or its login middleware. Anything else, such as
    /// a proxy page during a deploy, throws, so the app keeps what it last knew (#145).
    private func probeFeatures(on origin: URL, version: String) async throws -> FeaturesProbe {
        try Task.checkCancellation()
        let metadata = AuthFeaturesMetadata()
        let probe = Client(serverURL: origin, transport: probeTransport, middlewares: [metadata])
        let headers = Operations.AuthFeatures.Input.Headers(xHestiaContractVersion: version)
        do {
            let ok: Operations.AuthFeatures.Output.Ok
            switch try await probe.authFeatures(.init(headers: headers)) {
            case .ok(let answer): ok = answer
            case .undocumented(401, _), .undocumented(403, _), .undocumented(404, _), .undocumented(405, _):
                return (.legacy, false, nil, nil, nil)
            case .undocumented(let code, _): throw mapStatus(code)
            }
            let payload = try ok.body.json
            var features = payload.serverFeatures(qrOrigin: await metadata.origin, contractVersion: version)
            let groupAdvertised = await metadata.receiptDeviceGroupDetail
            features.receiptDeviceGroupDetail = version == ReceiptDeviceGroupContract.version
                && features.supports(.deviceExchange) && groupAdvertised == true
            // Hestia omits every versioned flag when it rejects the requested contract.
            let alarmFlags = features.supports(.capabilities) ? await metadata.hasAlarmContractFlags : nil
            let renewalRetry = version == DeviceRenewalContract.version || version == PresenceOnlyExchangeContract.version
                ? await metadata.deviceTokenRenewalRetry : nil
            let presenceOnly = version == PresenceOnlyExchangeContract.version
                ? await metadata.deviceTokenPresenceOnly : nil
            try Task.checkCancellation()
            return (features, payload.receiptDeviceEvidence != nil || payload.receiptDeviceTransactionSearch != nil,
                    alarmFlags, renewalRetry, presenceOnly)
        } catch {
            let underlying = (error as? ClientError)?.underlyingError ?? error
            if let urlError = underlying as? URLError { throw urlError }
            if underlying is CancellationError { throw CancellationError() }
            throw APIError.wrap(underlying)
        }
    }

    func capabilities(on origin: URL, features: ServerFeatures) async throws -> Capabilities {
        try await capabilities(using: requestClient(on: origin), features: features)
    }

    func verifyLegacySession(_ session: BoundSession, features: ServerFeatures) async throws -> Capabilities {
        try await capabilities(using: makeClient(on: session.origin, session: session), features: features)
    }

    private func capabilities(using client: Client, features: ServerFeatures) async throws -> Capabilities {
        try Task.checkCancellation()
        guard features.supports(.capabilities) else {
            let identity = try await whoami(using: client)
            return Capabilities.fromLegacyRole(role: identity.role, user: identity.user)
        }
        do {
            switch try await client.meCapabilities(.init()) {
            case .ok(let ok): return try ok.body.json.capabilities
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    func discovery() async throws -> Components.Schemas.Discovery {
        let client = requestClient()
        do {
            switch try await client.discovery(.init()) {
            case .ok(let ok): return try ok.body.json
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    @discardableResult
    func login(user: String, password: String, on origin: URL) async throws -> Components.Schemas.LoginSuccess {
        let client = makeClient(on: origin, session: nil)
        do {
            switch try await client.login(.init(body: .json(.init(bearer: true, password: password, user: user)))) {
            case .ok(let ok): return try ok.body.json
            case .unauthorized: throw APIError.unauthorized
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    /// Logs a signed-out bearer out on the origin it was issued for. Never throws.
    /// Only 408, 429, 502, 503 (hestia#408 `logout_unavailable`), 504 and network failures are worth a retry.
    @discardableResult
    func remoteLogout(token: String, origin: URL) async -> LogoutOutcome {
        let session = BoundSession(origin: origin, actor: nil, token: token)
        do {
            switch try await makeClient(on: origin, session: session).logout(.init()) {
            case .ok: return .revoked
            case .undocumented(let code, _): return Self.logoutOutcome(status: code)
            }
        } catch {
            return Self.logoutOutcome(error: error)
        }
    }

    static func logoutOutcome(status: Int) -> LogoutOutcome {
        switch status {
        case 200..<300, 401: .revoked
        // 503 is hestia#408's logout_unavailable. 408, 502 and 504 come from a proxy while hestia is unreachable.
        // 429 means the logout was throttled, not that the bearer was revoked.
        case 408, 429, 502, 503, 504: .retry
        default: .rejected
        }
    }

    static func logoutOutcome(error: any Error) -> LogoutOutcome {
        let underlying = (error as? ClientError)?.underlyingError ?? error
        // A cancelled or unreachable request left the bearer valid: keep it for the next pass.
        if underlying is URLError || underlying is CancellationError { return .retry }
        return .rejected
    }

    func setSwitch(node: Int, on: Bool, endpoint: Int? = nil) async throws {
        try await sendControl(._switch(.init(endpoint: endpoint, node: node, on: on, op: ._switch)))
    }

    func setCover(node: Int, value: Int) async throws {
        try await sendControl(.cover(.init(node: node, op: .cover, value: max(0, min(99, value)))))
    }

    /// Run a house-wide scene (all lights/blinds). The server expands the sweep
    /// and honors the registry's whole-home exclusions, which aren't exposed to
    /// clients — so this must stay a single server-side call. `value` is the wire
    /// position (0–99) for `blindsSet`; nil for the valueless sweeps.
    func scene(_ op: Components.Schemas.SceneRequest.OpPayload, value: Int?) async throws {
        let client = requestClient()
        do {
            let wire = value.map { max(0, min(99, $0)) }
            switch try await client.scene(.init(body: .json(.init(op: op, value: wire)))) {
            case .ok: return
            case .badRequest: throw APIError.http(400)
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    func setThermostat(node: Int, celsius: Int) async throws {
        try await sendControl(.thermostat(.init(celsius: .init(value1: max(4, min(28, celsius))), node: node, op: .thermostat)))
    }

    func setThermostatPower(node: Int, on: Bool) async throws {
        try await sendControl(.thermostatPower(.init(node: node, on: on, op: .thermostatPower)))
    }

    /// Transmit a saved Flipper IR signal — used for the A/C (klima) panel.
    func sendIR(file: String, button: String) async throws {
        let client = requestClient()
        do {
            switch try await client.ir(.init(body: .json(.init(button: button, file: file)))) {
            case .ok: return
            case .badRequest: throw APIError.http(400)
            case .serviceUnavailable: throw APIError.http(503)
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    private func sendControl(_ body: Components.Schemas.ControlRequest) async throws {
        let client = requestClient()
        do {
            switch try await client.control(.init(body: .json(body))) {
            case .ok: return
            case .badRequest: throw APIError.http(400)
            case .serviceUnavailable: throw APIError.http(503)
            case .undocumented(let code, _): throw mapStatus(code)
            }
        } catch { throw Self.requestError(error) }
    }

    func mapStatus(_ code: Int) -> APIError {
        switch code {
        case 401: .unauthorized
        case 403: .forbidden
        default: .http(code)
        }
    }

    private static func requestError(_ error: any Error) -> any Error {
        if APIError.isCancellation(error) { return CancellationError() }
        return APIError.wrap(error)
    }
}
