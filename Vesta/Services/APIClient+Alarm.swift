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
