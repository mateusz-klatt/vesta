import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Binds one alarm request to the actor's session and maps every non-200 status to
/// ``AlarmAPIError`` before the generated client decodes the body.
struct AlarmSessionMiddleware: ClientMiddleware {
    let target: AlarmSessionTarget
    var legacyPush = false

    private static let retryAfterHeader = HTTPField.Name("Retry-After")!
    static let maximumRetryAfter: TimeInterval = 60

    private struct ErrorBody: Decodable {
        let error: String?
        let ok: Bool?
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard request.path?.hasPrefix("/api/alarm/") == true, OriginMatcher.matches(baseURL, target.origin),
              !target.token.isEmpty else { throw AlarmAPIError.unauthorized }
        var request = request
        request.headerFields[.cookie] = nil
        request.headerFields[.authorization] = "Bearer \(target.token)"
        BearerAuthMiddleware.applyAlarmContract(to: &request, operationID: operationID, legacyPush: legacyPush)
        let (response, responseBody) = try await next(request, body, baseURL)
        let status = response.status.code
        guard status != 200 else { return (response, responseBody) }
        if operationID == Operations.RegisterAlarmPushToken.id || operationID == Operations.UnregisterAlarmPushToken.id {
            throw await pushFailure(response, body: responseBody)
        }
        if operationID == Operations.AckAllAlarmEvents.id {
            switch status {
            case 400 where await Self.errorCode(in: responseBody) == "contract_version_invalid":
                throw AlarmAPIError.ackAllUnsupported
            case 400: throw AlarmAPIError.rejected
            case 404:
                // hestia reports an unknown or expired boundary as alarm_event_missing.
                throw await Self.errorCode(in: responseBody) == "alarm_event_missing"
                    ? AlarmAPIError.notFound : AlarmAPIError.ackAllUnsupported
            case 405: throw AlarmAPIError.ackAllUnsupported
            default: break
            }
        }
        throw await Self.failure(status: status, body: responseBody, retryAfter: response.headerFields[Self.retryAfterHeader],
                                 missingCode: Self.missingCode(for: request.path ?? ""))
    }

    private func pushFailure(_ response: HTTPResponse, body: HTTPBody?) async -> AlarmAPIError {
        let status = response.status.code
        let contentType = response.headerFields[.contentType]?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        if status == 404, contentType == nil || contentType == "application/octet-stream",
           response.headerFields[.contentLength] == "0" {
            if let body {
                guard let data = try? await Data(collecting: body, upTo: 1), data.isEmpty else { return .transient }
            }
            return .missingPushRoute
        }
        if [400, 403, 404].contains(status) {
            let code = contentType == "application/json" ? await Self.errorCode(in: body, requireFailure: true) : nil
            switch (status, code) {
            case (400, "contract_version_invalid") where !legacyPush,
                 (400, "alarm_invalid_request") where !legacyPush:
                return .pushRegistrationUnsupported
            case (400, "contract_version_invalid"): return .unavailable
            case (400, _): return .rejected
            case (403, "auth_forbidden"), (403, "alarm_device_forbidden"): return .forbidden
            case (404, "auth_not_found"), (404, "alarm_unavailable"): return .unavailable
            default: return .transient
            }
        }
        return await Self.failure(status: status, body: body, retryAfter: response.headerFields[Self.retryAfterHeader],
                                  missingCode: nil)
    }

    /// The 404 code that means this operation's own target is gone. Any other 404 means no such route.
    private static func missingCode(for path: String) -> String? {
        switch path {
        case "/api/alarm/events/ack": "alarm_event_missing"
        case AlarmDevicesContract.unenrollPath: "alarm_device_missing"
        case "/api/alarm/members/leave-out": "alarm_member_missing"
        default: nil
        }
    }

    private static func failure(status: Int, body: HTTPBody?, retryAfter: String?, missingCode: String?) async -> AlarmAPIError {
        switch status {
        case 400:
            // An older hestia refuses the 0.91.0 push contract: the feature is not there yet.
            let code = await errorCode(in: body)
            return code == "contract_version_invalid" ? .unavailable : .rejected
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404:
            let code = await errorCode(in: body)
            return code != nil && code == missingCode ? .notFound : .unavailable
        case 409: return .conflict
        case 413, 415, 422: return .rejected
        case 429:
            return .rateLimited(retryAfter: HTTPRetryAfter.delay(retryAfter, now: Date(), maximum: maximumRetryAfter))
        default: return .transient
        }
    }

    private static func errorCode(in body: HTTPBody?, requireFailure: Bool = false) async -> String? {
        guard let body, let data = try? await Data(collecting: body, upTo: 16 * 1024) else { return nil }
        guard let decoded = try? JSONDecoder().decode(ErrorBody.self, from: data),
              !requireFailure || decoded.ok == false else { return nil }
        return decoded.error
    }
}
