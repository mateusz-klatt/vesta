import Foundation
import OSLog

struct SSESessionSnapshot: Sendable {
    let origin: URL
    let token: String?
    /// Sent as `X-Hestia-Contract-Version` only when negotiated (0.90.0 adds the `alarm` frame).
    let contractVersion: String?

    init(origin: URL, session: BoundSession? = nil, contractVersion: String? = nil) {
        self.origin = origin
        self.contractVersion = contractVersion
        if let session, OriginMatcher.matches(origin, session.origin) {
            token = session.token
        } else {
            token = nil
        }
    }
}

/// Consumes hestia's `/api/events` SSE stream. Emits `.connected` once the stream
/// is live (HTTP 200), then a `.change` per device-state frame. A single call covers
/// one connection; hestia closes the stream after its max lifetime (it expects
/// clients to reconnect, like a browser EventSource), so `AppState` loops over this.
enum EventStream {
    static let log = Logger(subsystem: "ie.klatt.vesta", category: "sse")

    enum Event: Equatable, Sendable {
        case connected            // stream is live — reset reconnect backoff
        case change(node: Int?)   // a state frame (node id, or nil for activity/discovery)
        case alarm                // a pending alarm fired (contract 0.90.0); carries no sensor name
        case unauthorized
        case forbidden
    }

    private struct Frame: Decodable {
        let type: String?
        let node: Int?
    }

    static func changes(snapshot: SSESessionSnapshot, session: URLSession = HTTPSession.shared) -> AsyncStream<Event> {
        AsyncStream { continuation in
            let task = Task {
                let url = snapshot.origin.appendingPathComponent("api/events")
                var request = URLRequest(url: url)
                request.setValue(AppConfig.ContentType.eventStream, forHTTPHeaderField: "Accept")
                if let token = snapshot.token {
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                }
                if let contract = snapshot.contractVersion {
                    request.setValue(contract, forHTTPHeaderField: "X-Hestia-Contract-Version")
                }
                log.debug("SSE connecting")
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode
                    guard status == 200 else {
                        if status == 401 { continuation.yield(.unauthorized) }
                        if status == 403 { continuation.yield(.forbidden) }
                        log.error("SSE bad status \(status ?? -1)")
                        continuation.finish()
                        return
                    }
                    log.notice("SSE connected")
                    continuation.yield(.connected)
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard line.hasPrefix("data:") else { continue }   // skip :keepalive comments
                        let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        continuation.yield(event(for: json))
                    }
                } catch {
                    log.error("SSE error: \(error.localizedDescription, privacy: .private)")
                }
                log.notice("SSE finished")
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One `data:` line. An `alarm` frame refreshes the alarm screen only; everything else reloads discovery.
    static func event(for json: String) -> Event {
        let frame = try? JSONDecoder().decode(Frame.self, from: Data(json.utf8))
        if frame?.type == "alarm" { return .alarm }
        return .change(node: frame?.type == "state" ? frame?.node : nil)
    }
}
