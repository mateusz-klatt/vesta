import Foundation
import Security

/// What `POST /api/logout` did with a signed-out bearer.
enum LogoutOutcome: Equatable, Sendable {
    /// 200, or 401 because the bearer is already invalid.
    case revoked
    /// Any other non-retryable answer, such as a 4xx. Retrying would not help.
    case rejected
    /// 408, 429, 502, 503 (`logout_unavailable`, hestia#408 fails closed), 504 or a network failure.
    /// The bearer may still be valid.
    case retry
}

/// A signed-out bearer whose server-side logout has not been confirmed yet.
/// The origin is the one the bearer was issued for, and the only one it is ever sent to.
struct PendingLogout: Codable, Equatable, Sendable {
    let origin: URL
    let token: String
    var attempts: Int
    var notBefore: Date
}

protocol PendingLogoutStore: Sendable {
    func load() throws -> [PendingLogout]
    /// Persists the whole queue. An empty queue removes the stored item.
    func save(_ entries: [PendingLogout]) throws
}

/// The Keychain calls the queue store makes, so tests can pin its attributes.
protocol PendingLogoutKeychain: Sendable {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: CFTypeRef?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ item: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemPendingLogoutKeychain: PendingLogoutKeychain {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: CFTypeRef?) {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ item: [String: Any]) -> OSStatus { SecItemAdd(item as CFDictionary, nil) }

    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

/// Keeps the queue in the device-only Keychain, like the sign-in session itself.
struct KeychainPendingLogoutStore: PendingLogoutStore {
    static let service = "ie.klatt.vesta.logout-queue"
    private let keychain: any PendingLogoutKeychain

    init(keychain: any PendingLogoutKeychain = SystemPendingLogoutKeychain()) {
        self.keychain = keychain
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pending",
        ]
    }

    func load() throws -> [PendingLogout] {
        var query = Self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return [] }
        if status == errSecInteractionNotAllowed { throw SessionKeychainError.locked }
        guard status == errSecSuccess, let data = item as? Data else { throw SessionKeychainError.readFailed }
        // An unreadable queue cannot be repaired. Dropping it leaves those bearers to expire on the server.
        return (try? JSONDecoder().decode([PendingLogout].self, from: data)) ?? []
    }

    func save(_ entries: [PendingLogout]) throws {
        guard !entries.isEmpty else {
            let status = keychain.delete(Self.query)
            if status != errSecItemNotFound { try Self.check(status) }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(entries),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = keychain.update(Self.query, attributes: attributes)
        guard status == errSecItemNotFound else { return try Self.check(status) }
        let added = keychain.add(Self.query.merging(attributes) { _, value in value })
        try Self.check(added == errSecDuplicateItem ? keychain.update(Self.query, attributes: attributes) : added)
    }

    private static func check(_ status: OSStatus) throws {
        if status == errSecInteractionNotAllowed { throw SessionKeychainError.locked }
        guard status == errSecSuccess else { throw SessionKeychainError.writeFailed }
    }
}

/// Retries the logout of signed-out bearers that Hestia could not revoke yet.
///
/// A sign-out records its bearer here before the first logout, so a 408, 429, 502, 503,
/// 504 or a network failure is retried on the next launch, foreground or sign-in, with backoff. A bearer
/// leaves the queue on 200 or 401, and on any other non-retryable answer. A bearer the
/// current session uses is never sent and is dropped instead. Tokens are never logged.
actor LogoutRetryQueue {
    static let capacity = 8
    static let baseDelay: Duration = .seconds(30)
    static let maxDelay: Duration = .seconds(3600)

    typealias Send = @Sendable (_ token: String, _ origin: URL) async -> LogoutOutcome

    private let store: any PendingLogoutStore
    private let send: Send
    private let isLive: @Sendable (String) -> Bool
    private let now: @Sendable () -> Date
    /// Bearers with a logout request in flight. A concurrent pass never sends them twice.
    private var sending: Set<String> = []
    private var pass: Task<Void, Never>?

    /// - Parameter isLive: whether a bearer belongs to the current session. Compared exactly.
    init(store: any PendingLogoutStore = KeychainPendingLogoutStore(),
         send: @escaping Send,
         isLive: @escaping @Sendable (String) -> Bool,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.send = send
        self.isLive = isLive
        self.now = now
    }

    /// Logs a signed-out bearer out now, and keeps it queued if Hestia could not revoke it.
    /// A bearer that cannot be queued (for example, a locked Keychain) still gets this one attempt.
    func revoke(token: String, origin: URL) async {
        guard !token.isEmpty, !isLive(token) else { return }
        let entry = PendingLogout(origin: origin, token: token, attempts: 0, notBefore: now())
        let queued = mutate { entries in
            entries.removeAll { $0.token == token }
            entries.append(entry)
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        }
        await attempt(entry, requireQueued: queued)
    }

    /// Retries every queued bearer whose backoff has elapsed. Concurrent calls share one pass.
    func retryDue() async {
        if let pass { return await pass.value }
        let task = Task { await runPass() }
        pass = task
        await task.value
        if pass == task { pass = nil }
    }

    func pending() -> [PendingLogout] { (try? store.load()) ?? [] }

    private func runPass() async {
        guard let entries = try? store.load() else { return }
        let current = now()
        let ceiling = current.addingTimeInterval(Self.seconds(Self.maxDelay))
        // A notBefore past the ceiling means the clock moved back. Treat it as due.
        for entry in entries where entry.notBefore <= current || entry.notBefore > ceiling {
            await attempt(entry, requireQueued: true)
        }
    }

    private func attempt(_ entry: PendingLogout, requireQueued: Bool) async {
        guard !sending.contains(entry.token) else { return }
        if isLive(entry.token) {
            // A sign-in committed this bearer again. Revoking it would sign the user out.
            remove(entry)
            return
        }
        // Another pass may have settled this entry while this one was suspended.
        if requireQueued, !pending().contains(where: { $0.token == entry.token && $0.origin == entry.origin }) { return }
        sending.insert(entry.token)
        let outcome = await send(entry.token, entry.origin)
        sending.remove(entry.token)
        // A sign-in may have committed this bearer during the request. Keep it out of the queue either way.
        if isLive(entry.token) { return remove(entry) }
        // Recheck after the suspension: apply the answer only to the entry as it is stored now.
        switch outcome {
        case .revoked, .rejected:
            remove(entry)
        case .retry:
            let retryAt = now()
            mutate { entries in
                guard let index = entries.firstIndex(where: { $0.token == entry.token && $0.origin == entry.origin })
                else { return }
                entries[index].attempts += 1
                entries[index].notBefore = retryAt.addingTimeInterval(Self.backoff(attempts: entries[index].attempts))
            }
        }
    }

    private func remove(_ entry: PendingLogout) {
        mutate { $0.removeAll { $0.token == entry.token && $0.origin == entry.origin } }
    }

    @discardableResult
    private func mutate(_ change: (inout [PendingLogout]) -> Void) -> Bool {
        do {
            var entries = try store.load()
            let before = entries
            change(&entries)
            if entries != before { try store.save(entries) }
            return true
        } catch {
            return false
        }
    }

    /// 30 s after the first failure, doubling up to an hour.
    static func backoff(attempts: Int) -> TimeInterval {
        let base = seconds(baseDelay)
        let exponent = Double(max(0, min(attempts - 1, 16)))
        return min(base * pow(2, exponent), seconds(maxDelay))
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
