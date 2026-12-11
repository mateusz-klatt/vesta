import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Binds one alarm request to the manager session it was captured with and maps every non-200 status to
/// ``AlarmAPIError`` before the generated client decodes the body.
struct AlarmSessionMiddleware: ClientMiddleware {
    let target: AlarmSessionTarget

    private static let retryAfterHeader = HTTPField.Name("Retry-After")!
    static let maximumRetryAfter: TimeInterval = 60

    private struct ErrorBody: Decodable {
        let error: String?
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
        let (response, responseBody) = try await next(request, body, baseURL)
        let status = response.status.code
        guard status != 200 else { return (response, responseBody) }
        throw await Self.failure(status: status, body: responseBody, retryAfter: response.headerFields[Self.retryAfterHeader])
    }

    static func failure(status: Int, body: HTTPBody?, retryAfter: String?) async -> AlarmAPIError {
        switch status {
        case 400:
            // An older hestia refuses the 0.91.0 push contract: the feature is not there yet.
            let code = await errorCode(in: body)
            return code == "contract_version_invalid" ? .unavailable : .rejected
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404:
            let code = await errorCode(in: body)
            return code == "alarm_event_missing" || code == "alarm_device_missing" ? .notFound : .unavailable
        case 409: return .conflict
        case 413, 415, 422: return .rejected
        case 429:
            return .rateLimited(retryAfter: HTTPRetryAfter.delay(retryAfter, now: Date(), maximum: maximumRetryAfter))
        default: return .transient
        }
    }

    private static func errorCode(in body: HTTPBody?) async -> String? {
        guard let body, let data = try? await Data(collecting: body, upTo: 16 * 1024) else { return nil }
        return (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
    }
}
