import Foundation
import HTTPTypes
import OpenAPIRuntime

/// The away-alarm presence report. The bearer middleware binds the captured device
/// credential, sends no contract header, and maps HTTP failures before decoding.
extension APIClient: PresenceReportingAPI {
    func reportPresence(
        _ state: ReportedPresence, to target: PresenceReportTarget, timeout: TimeInterval
    ) async throws -> AlarmPresenceResultWire {
        let client = Client(
            serverURL: target.origin,
            transport: presenceTransport(timeout),
            middlewares: [BearerAuthMiddleware(presence: target)]
        )
        do {
            return try await client.reportAlarmPresence(body: .json(.init(state: state))).ok.body.json
        } catch let error as ClientError {
            if APIError.isCancellation(error) { throw CancellationError() }
            throw error.underlyingError
        }
    }
}

extension APIClient: PresenceWithdrawingAPI {
    func withdrawPresence(from target: PresenceReportTarget) async throws -> PresenceWithdrawalResult {
        guard target.credential.token.hasPrefix("hdt1.") else { throw PresenceWithdrawalFailure.unavailable }
        var request = HTTPRequest(method: .delete, scheme: nil, authority: nil, path: AlarmPresenceContract.path)
        request.headerFields[.accept] = "application/json"
        request.headerFields[.authorization] = "Bearer \(target.credential.token)"
        request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!] = PresenceWithdrawalContract.version
        let (response, body) = try await transport.send(
            request, body: nil, baseURL: target.origin, operationID: PresenceWithdrawalContract.operationID
        )
        let status = response.status.code
        if status == 404 || status == 405 { throw PresenceWithdrawalFailure.unavailable }
        if status == 429 {
            let delay = HTTPRetryAfter.delay(response.headerFields[HTTPField.Name("Retry-After")!],
                                             now: Date(), maximum: PresenceWithdrawalContract.maximumRetryDelay)
            throw PresenceWithdrawalFailure.retryable(delay: PresenceWithdrawalContract.retryDelay(delay))
        }
        guard let body else { throw PresenceWithdrawalFailure.retryable(delay: nil) }
        let data = try await Data(collecting: body, upTo: 16 * 1024)
        if status == 200 {
            guard let result = try? JSONDecoder().decode(PresenceWithdrawalResult.self, from: data),
                  result.ok, result.tokenRevoked == result.issuedPermissions.isEmpty,
                  !result.issuedPermissions.contains(Permission.presenceReport.rawValue) else {
                throw PresenceWithdrawalFailure.retryable(delay: nil)
            }
            return result
        }
        let code = (try? JSONDecoder().decode(BudgetErrorEnvelope.self, from: data))?.code
        switch (status, code) {
        case (401, "device_token_revoked"): throw PresenceWithdrawalFailure.revoked
        case (401, "device_token_expired"): throw PresenceWithdrawalFailure.expired
        case (401, "device_token_invalid"): throw PresenceWithdrawalFailure.invalid
        case (400, "contract_version_invalid"): throw PresenceWithdrawalFailure.unavailable
        // Older Hestia builds reject this method in the device allowlist before routing.
        case (403, "budget_forbidden"): throw PresenceWithdrawalFailure.unavailable
        default: throw PresenceWithdrawalFailure.retryable(delay: nil)
        }
    }
}

/// The alarm screen and push registration use the actor's captured session bearer.
/// HTTP failures map before generated decoding.
extension APIClient: AlarmAPI, AlarmPushAPI {
    private func alarmClient(_ target: AlarmSessionTarget, legacyPush: Bool = false) -> Client {
        Client(serverURL: target.origin, transport: transport, middlewares: [
            AlarmSessionMiddleware(target: target, legacyPush: legacyPush)
        ])
    }

    private func alarmCall<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as ClientError {
            if APIError.isCancellation(error) { throw CancellationError() }
            throw (error.underlyingError as? AlarmAPIError) ?? AlarmAPIError.transient
        } catch let error as AlarmAPIError {
            throw error
        } catch {
            if APIError.isCancellation(error) { throw CancellationError() }
            throw AlarmAPIError.transient
        }
    }

    func alarmStatus(at target: AlarmSessionTarget) async throws -> AlarmStatusWire {
        try await alarmCall { try await alarmClient(target).getAlarmStatus().ok.body.json }
    }

    func alarmEvents(cursor: String?, limit: Int, at target: AlarmSessionTarget) async throws -> AlarmEventsPageWire {
        // The version only adds fire_at. An older hestia ignores it here, so pages stay readable across rollbacks.
        try await alarmCall {
            try await alarmClient(target).listAlarmEvents(query: .init(limit: limit, cursor: cursor)).ok.body.json
        }
    }

    func setAlarmMode(_ mode: AlarmSettableMode, at target: AlarmSessionTarget) async throws -> AlarmModeResultWire {
        try await alarmCall { try await alarmClient(target).setAlarmMode(body: .json(.init(mode: mode))).ok.body.json }
    }

    func acknowledgeAlarmEvent(id: String, at target: AlarmSessionTarget) async throws -> AlarmEventRecordWire {
        try await alarmCall { try await alarmClient(target).ackAlarmEvent(body: .json(.init(id: id))).ok.body.json.event }
    }

    func acknowledgeAllAlarmEvents(through id: String, at target: AlarmSessionTarget) async throws -> Int {
        let result = try await alarmCall {
            try await alarmClient(target).ackAllAlarmEvents(
                headers: .init(xHestiaContractVersion: AlarmContract.memberAccessProbeVersion), body: .json(.init(through: id))
            ).ok.body.json
        }
        guard result.ok, result.acknowledged >= 0 else { throw AlarmAPIError.transient }
        return result.acknowledged
    }

    func leaveAlarmMemberOut(_ choice: AlarmLeaveOut, at target: AlarmSessionTarget) async throws -> Bool {
        let result = try await alarmCall {
            try await alarmClient(target).leaveAlarmMemberOut(
                headers: .init(xHestiaContractVersion: AlarmContract.membersVersion),
                body: .json(.init(leftOut: choice.leftOut, username: choice.username))
            ).ok.body.json
        }
        guard result.ok, result.username == choice.username, result.leftOut == choice.leftOut else {
            throw AlarmAPIError.transient
        }
        return result.effectiveArmed
    }

    func registerAlarmPush(_ registration: AlarmPushRegistration, at target: AlarmSessionTarget) async throws {
        let request = AlarmPushRegisterRequestWire(deviceInstallId: registration.installID, provider: "apns",
                                                   token: registration.token, env: registration.environment.rawValue,
                                                   registrationId: registration.registrationID)
        try await pushCall(at: target) {
            try await alarmClient(target, legacyPush: registration.registrationID == nil).registerAlarmPushToken(
                headers: .init(xHestiaContractVersion: AlarmContract.pushVersion), body: .json(request)
            ).ok.body.json
        }
    }

    func unregisterAlarmPush(installID: String, registrationID: String? = nil, at target: AlarmSessionTarget) async throws {
        try await pushCall(at: target) {
            try await alarmClient(target, legacyPush: registrationID == nil).unregisterAlarmPushToken(
                headers: .init(xHestiaContractVersion: AlarmContract.pushVersion),
                body: .json(.init(deviceInstallId: installID, registrationId: registrationID))
            ).ok.body.json
        }
    }

    private func pushCall(at target: AlarmSessionTarget, _ send: () async throws -> AlarmOkWire) async throws {
        do {
            let result = try await alarmCall(send)
            guard result.ok else { throw AlarmAPIError.transient }
        } catch AlarmAPIError.missingPushRoute {
            // Legacy hestia sends an empty 404. Confirm it also omits all versioned features at 0.91.0
            // before treating that response as a missing route. A proxy can also send an empty 404.
            let supported = try? await probeLegacyAlarmPushSupport(on: target.origin)
            try Task.checkCancellation()
            throw supported == false ? AlarmAPIError.unavailable : AlarmAPIError.transient
        }
    }
}

/// Presence devices (hestia #453, contract 0.94.0). The pinned spec does not carry these routes, so the two
/// calls are written by hand instead of generated, and only they send these contract headers.
extension APIClient: AlarmDevicesAPI {
    /// An older hestia is asked again with the contract that it knows.
    func alarmDevices(at target: AlarmSessionTarget) async throws -> [AlarmDeviceWire] {
        do {
            return try await alarmDevices(contract: AlarmDevicesContract.listVersion, at: target)
        } catch AlarmAPIError.unavailable {
            return try await alarmDevices(contract: AlarmDevicesContract.version, at: target)
        }
    }

    private func alarmDevices(contract: String, at target: AlarmSessionTarget) async throws -> [AlarmDeviceWire] {
        let list: AlarmDevicesListWire = try await alarmDevicesCall(
            .get, AlarmDevicesContract.listPath, operationID: AlarmDevicesContract.listOperationID,
            contract: contract, json: nil, at: target
        )
        return list.devices
    }

    func unenrollAlarmDevice(id: String, at target: AlarmSessionTarget) async throws -> AlarmDeviceUnenrollResultWire {
        let json = try JSONEncoder().encode(AlarmDeviceUnenrollRequestWire(deviceId: id))
        return try await alarmDevicesCall(
            .post, AlarmDevicesContract.unenrollPath, operationID: AlarmDevicesContract.unenrollOperationID,
            contract: AlarmDevicesContract.version, json: json, at: target
        )
    }

    private func alarmDevicesCall<Response: Decodable & Sendable>(
        _ method: HTTPRequest.Method, _ path: String, operationID: String, contract: String, json: Data?,
        at target: AlarmSessionTarget
    ) async throws -> Response {
        try await alarmCall {
            var request = HTTPRequest(method: method, scheme: nil, authority: nil, path: path)
            request.headerFields[.accept] = "application/json"
            request.headerFields[HTTPField.Name("X-Hestia-Contract-Version")!] = contract
            if json != nil { request.headerFields[.contentType] = "application/json" }
            let (_, responseBody) = try await AlarmSessionMiddleware(target: target).intercept(
                request, body: json.map { HTTPBody($0) }, baseURL: target.origin, operationID: operationID
            ) { [transport] outgoing, payload, origin in
                let sent = try await transport.send(outgoing, body: payload, baseURL: origin, operationID: operationID)
                // 501 from a hestia without these routes, like its 404: not there yet, rather than a failure to retry.
                if sent.0.status.code == 501 { throw AlarmAPIError.unavailable }
                return sent
            }
            guard let responseBody else { throw AlarmAPIError.transient }
            let data = try await Data(collecting: responseBody, upTo: 1_048_576)
            return try JSONDecoder().decode(Response.self, from: data)
        }
    }
}
