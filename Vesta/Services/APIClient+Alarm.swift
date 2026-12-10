import OpenAPIRuntime

/// The away-alarm presence report. The bearer middleware binds the captured device
/// credential, sends no contract header, and maps HTTP failures before decoding.
extension APIClient: PresenceReportingAPI {
    func reportPresence(_ state: ReportedPresence, to target: PresenceReportTarget) async throws -> AlarmPresenceResultWire {
        let client = Client(
            serverURL: target.origin,
            transport: transport,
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

/// The alarm screen and push registration. Every request carries only the manager-session bearer it was
/// captured with, never a device token or cookie, and HTTP failures map before generated decoding.
extension APIClient: AlarmAPI, AlarmPushAPI {
    private func alarmClient(_ target: AlarmSessionTarget) -> Client {
        Client(serverURL: target.origin, transport: transport, middlewares: [AlarmSessionMiddleware(target: target)])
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

    func registerAlarmPush(_ registration: AlarmPushRegistration, at target: AlarmSessionTarget) async throws {
        let request = AlarmPushRegisterRequestWire(deviceInstallId: registration.installID, provider: "apns",
                                                   token: registration.token, env: registration.environment.rawValue)
        _ = try await alarmCall {
            try await alarmClient(target).registerAlarmPushToken(
                headers: .init(xHestiaContractVersion: AlarmContract.pushVersion), body: .json(request)
            ).ok
        }
    }

    func unregisterAlarmPush(installID: String, at target: AlarmSessionTarget) async throws {
        _ = try await alarmCall {
            try await alarmClient(target).unregisterAlarmPushToken(
                headers: .init(xHestiaContractVersion: AlarmContract.pushVersion),
                body: .json(.init(deviceInstallId: installID))
            ).ok
        }
    }
}
