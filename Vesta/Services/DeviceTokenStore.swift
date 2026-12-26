import Foundation
import Security

enum DeviceTokenProvenance: String, Codable, Equatable, Sendable {
    case exchanged, legacyPasswordLogin, legacyCodeRedeem, legacyMigrated1x
}

struct ReceiptCodeSessionHandoff: Codable, Equatable, Sendable {
    let actor: String
    let previousCommitID: UUID
}

/// Non-recursive snapshot of the ended token used to renew an unused successor under 0.126.0.
struct StoredDeviceRenewalPrior: Codable, Equatable, Sendable {
    let server: URL
    let provenance: DeviceTokenProvenance
    let actor: String?
    let owner: String?
    let ownerKey: String?
    let deviceScope: DeviceTokenScope?
    let issuedPermissions: [String]?
    let lastUsableCeiling: [String]?
    let credential: ReceiptDeviceToken

    init(_ token: StoredReceiptDeviceToken) {
        server = token.server
        provenance = token.provenance
        actor = token.actor
        owner = token.owner
        ownerKey = token.ownerKey
        deviceScope = token.deviceScope
        issuedPermissions = token.issuedPermissions
        lastUsableCeiling = token.lastUsableCeiling
        credential = token.credential
    }

    func asRetiredToken() -> StoredReceiptDeviceToken {
        StoredReceiptDeviceToken(
            server: server, provenance: provenance, actor: actor, owner: owner, ownerKey: ownerKey,
            issuedPermissions: issuedPermissions, lastUsableCeiling: lastUsableCeiling,
            deviceScope: deviceScope, retired: true, credential: credential
        )
    }
}

struct StoredReceiptDeviceToken: Codable, Equatable, Sendable {
    let server: URL
    let provenance: DeviceTokenProvenance
    let actor: String?
    let owner: String?
    let ownerKey: String?
    let deviceScope: DeviceTokenScope?
    let issuedPermissions: [String]?
    let lastUsableCeiling: [String]?
    // A code redeem supplies no identity. Associate it with the session that
    // redeemed it without claiming the credential belongs to that actor.
    let sessionCommitID: UUID?
    let codeSessionHandoff: ReceiptCodeSessionHandoff?
    /// Persisted on a pending-revocation entry staged by an explicit Unpair so a failed active-slot
    /// clear + rollback never lets a relaunched retry revoke a credential the app told the user stayed paired.
    let fromExplicitUnpair: Bool?
    /// True once hestia rejected this bearer as `device_token_expired`. Kept only for 0.126.0 renewal.
    let retired: Bool?
    /// Ended bearer used to obtain this token; kept until the replacement is accepted once.
    let renewalPrior: StoredDeviceRenewalPrior?
    /// True after opting out on an ended presence-only token until hestia drops any unused renewal successor.
    let optOutPending: Bool?
    let credential: ReceiptDeviceToken

    init(server: URL, provenance: DeviceTokenProvenance = .legacyMigrated1x,
         actor: String? = nil, owner: String? = nil, ownerKey: String? = nil,
         issuedPermissions: [String]? = nil, lastUsableCeiling: [String]? = nil, deviceScope: DeviceTokenScope? = nil,
         sessionCommitID: UUID? = nil, codeSessionHandoff: ReceiptCodeSessionHandoff? = nil,
         fromExplicitUnpair: Bool? = nil,
         retired: Bool? = nil,
         renewalPrior: StoredDeviceRenewalPrior? = nil,
         optOutPending: Bool? = nil,
         credential: ReceiptDeviceToken) {
        self.server = server
        self.provenance = provenance
        self.actor = actor
        self.owner = owner
        self.ownerKey = ownerKey
        self.deviceScope = deviceScope
        self.issuedPermissions = issuedPermissions
        self.lastUsableCeiling = lastUsableCeiling
        self.sessionCommitID = sessionCommitID
        self.codeSessionHandoff = codeSessionHandoff
        self.fromExplicitUnpair = fromExplicitUnpair
        self.retired = retired
        self.renewalPrior = renewalPrior
        self.optOutPending = optOutPending
        self.credential = credential
    }

    private enum CodingKeys: String, CodingKey {
        case server, provenance, actor, owner, ownerKey, deviceScope, issuedPermissions, lastUsableCeiling, sessionCommitID, codeSessionHandoff, fromExplicitUnpair, retired, renewalPrior, optOutPending, credential
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        server = try container.decode(URL.self, forKey: .server)
        provenance = try container.decodeIfPresent(DeviceTokenProvenance.self, forKey: .provenance) ?? .legacyMigrated1x
        actor = try container.decodeIfPresent(String.self, forKey: .actor)
        owner = try container.decodeIfPresent(String.self, forKey: .owner)
        ownerKey = try container.decodeIfPresent(String.self, forKey: .ownerKey)
        deviceScope = try container.decodeIfPresent(DeviceTokenScope.self, forKey: .deviceScope)
        issuedPermissions = try container.decodeIfPresent([String].self, forKey: .issuedPermissions)
        lastUsableCeiling = try container.decodeIfPresent([String].self, forKey: .lastUsableCeiling)
        sessionCommitID = try container.decodeIfPresent(UUID.self, forKey: .sessionCommitID)
        codeSessionHandoff = try container.decodeIfPresent(ReceiptCodeSessionHandoff.self, forKey: .codeSessionHandoff)
        fromExplicitUnpair = try container.decodeIfPresent(Bool.self, forKey: .fromExplicitUnpair)
        retired = try container.decodeIfPresent(Bool.self, forKey: .retired)
        renewalPrior = try container.decodeIfPresent(StoredDeviceRenewalPrior.self, forKey: .renewalPrior)
        optOutPending = try container.decodeIfPresent(Bool.self, forKey: .optOutPending)
        credential = try container.decode(ReceiptDeviceToken.self, forKey: .credential)
    }

    func withScope(actor: String?, sessionCommitID: UUID? = nil, codeSessionHandoff: ReceiptCodeSessionHandoff? = nil) -> Self {
        Self(server: server, provenance: provenance, actor: actor, owner: owner, ownerKey: ownerKey,
             issuedPermissions: issuedPermissions, lastUsableCeiling: lastUsableCeiling, deviceScope: deviceScope,
             sessionCommitID: sessionCommitID, codeSessionHandoff: codeSessionHandoff,
             fromExplicitUnpair: fromExplicitUnpair, retired: retired, renewalPrior: renewalPrior,
             optOutPending: optOutPending, credential: credential)
    }

    func withExplicitUnpair(_ value: Bool?) -> Self {
        Self(server: server, provenance: provenance, actor: actor, owner: owner, ownerKey: ownerKey,
             issuedPermissions: issuedPermissions, lastUsableCeiling: lastUsableCeiling, deviceScope: deviceScope,
             sessionCommitID: sessionCommitID, codeSessionHandoff: codeSessionHandoff,
             fromExplicitUnpair: value, retired: retired, renewalPrior: renewalPrior,
             optOutPending: optOutPending, credential: credential)
    }

    func withRetired(_ value: Bool?) -> Self {
        Self(server: server, provenance: provenance, actor: actor, owner: owner, ownerKey: ownerKey,
             issuedPermissions: issuedPermissions, lastUsableCeiling: lastUsableCeiling, deviceScope: deviceScope,
             sessionCommitID: sessionCommitID, codeSessionHandoff: codeSessionHandoff,
             fromExplicitUnpair: fromExplicitUnpair, retired: value, renewalPrior: nil,
             optOutPending: optOutPending, credential: credential)
    }

    func withRenewalPrior(_ value: StoredDeviceRenewalPrior?) -> Self {
        Self(server: server, provenance: provenance, actor: actor, owner: owner, ownerKey: ownerKey,
             issuedPermissions: issuedPermissions, lastUsableCeiling: lastUsableCeiling, deviceScope: deviceScope,
             sessionCommitID: sessionCommitID, codeSessionHandoff: codeSessionHandoff,
             fromExplicitUnpair: fromExplicitUnpair, retired: retired, renewalPrior: value,
             optOutPending: optOutPending, credential: credential)
    }

    func withOptOutPending(_ value: Bool?) -> Self {
        Self(server: server, provenance: provenance, actor: actor, owner: owner, ownerKey: ownerKey,
             issuedPermissions: issuedPermissions, lastUsableCeiling: lastUsableCeiling, deviceScope: deviceScope,
             sessionCommitID: sessionCommitID, codeSessionHandoff: codeSessionHandoff,
             fromExplicitUnpair: fromExplicitUnpair, retired: retired, renewalPrior: renewalPrior,
             optOutPending: value, credential: credential)
    }

    func isCodeBound(to commitID: UUID) -> Bool {
        sessionCommitID == commitID || codeSessionHandoff?.previousCommitID == commitID
    }

    func matchesDevice(_ other: Self) -> Bool {
        OriginMatcher.matches(server, other.server) && credential.tokenID == other.credential.tokenID
    }

    func matchesBearer(_ other: Self) -> Bool {
        matchesDevice(other) && credential.token == other.credential.token
    }
}

@MainActor
protocol DeviceTokenStoring {
    func load() throws -> StoredReceiptDeviceToken?
    func save(_ token: StoredReceiptDeviceToken) throws
    func clear() throws
    func loadPendingRevocations() throws -> [StoredReceiptDeviceToken]
    func savePendingRevocations(_ tokens: [StoredReceiptDeviceToken]) throws
    func hasPendingRevocationOverflow() throws -> Bool
    func markPendingRevocationOverflow() throws
    func loadRotationJournal() throws -> [RotationJournalRecord]
    func saveRotationJournal(_ records: [RotationJournalRecord]) throws
    func loadRollbackQuarantine() throws -> [StoredReceiptDeviceToken]
    func saveRollbackQuarantine(_ tokens: [StoredReceiptDeviceToken]) throws
    func loadUntrustedExchangeTokens() throws -> [StoredReceiptDeviceToken]
    func saveUntrustedExchangeTokens(_ tokens: [StoredReceiptDeviceToken]) throws
    func loadDeviceExchangeLimits() throws -> [DeviceExchangeLimit]
    func saveDeviceExchangeLimits(_ limits: [DeviceExchangeLimit]) throws
    /// Moves every item this store owns to its current accessibility class. Idempotent; false while
    /// an item cannot be updated yet (for example the iPhone is locked), so the caller retries later.
    func migrateAccessibility() -> Bool
}

private let pendingRevocationLimit = 5

extension DeviceTokenStoring {
    func hasPendingRevocationOverflow() throws -> Bool { false }
    func markPendingRevocationOverflow() throws {}
    func loadRotationJournal() throws -> [RotationJournalRecord] { [] }
    func saveRotationJournal(_ records: [RotationJournalRecord]) throws { throw DevicePairingError.storage }
    func loadRollbackQuarantine() throws -> [StoredReceiptDeviceToken] { [] }
    func saveRollbackQuarantine(_ tokens: [StoredReceiptDeviceToken]) throws { throw DevicePairingError.storage }
    func loadUntrustedExchangeTokens() throws -> [StoredReceiptDeviceToken] { [] }
    func saveUntrustedExchangeTokens(_ tokens: [StoredReceiptDeviceToken]) throws { throw DevicePairingError.storage }
    func loadDeviceExchangeLimits() throws -> [DeviceExchangeLimit] { [] }
    func saveDeviceExchangeLimits(_ limits: [DeviceExchangeLimit]) throws { throw DevicePairingError.storage }
    func migrateAccessibility() -> Bool { true }

    func addPendingRevocation(_ token: StoredReceiptDeviceToken, preservingExisting: Bool = false) throws {
        var pending = try loadPendingRevocations()
        if let index = pending.firstIndex(where: token.matchesBearer) {
            if token.fromExplicitUnpair != true, pending[index].fromExplicitUnpair == true {
                pending[index] = token
            } else if preservingExisting || pending.count <= pendingRevocationLimit {
                return
            }
        } else {
            pending.append(token)
        }
        if !preservingExisting, pending.count > pendingRevocationLimit { try markPendingRevocationOverflow() }
        try savePendingRevocations(preservingExisting ? pending : Array(pending.suffix(pendingRevocationLimit)))
    }

    func removePendingRevocation(_ token: StoredReceiptDeviceToken) throws {
        var pending = try loadPendingRevocations()
        let originalCount = pending.count
        pending.removeAll { $0.matchesBearer(token) }
        if pending.count != originalCount { try savePendingRevocations(pending) }
    }
}

@MainActor
protocol DeviceTokenKeychain {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: CFTypeRef?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ item: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemDeviceTokenKeychain: DeviceTokenKeychain {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: CFTypeRef?) {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ item: [String: Any]) -> OSStatus {
        SecItemAdd(item as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

struct KeychainDeviceTokenStore: DeviceTokenStoring {
    /// Readable after the first unlock since boot, so a region wake on a locked iPhone can still report
    /// presence with the device token. Never synced to iCloud and never restored onto another device.
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    /// Every item suffix this store writes, after the base account.
    static let itemSuffixes = ["", "-pending-revocations", "-revocation-overflow", "-rotation-journal",
                               "-rollback-quarantine", "-untrusted-exchanges", "-exchange-limits", "-device-name"]

    private let account: String
    private let keychain: any DeviceTokenKeychain

    init(account: String = "receipts", keychain: any DeviceTokenKeychain = SystemDeviceTokenKeychain()) {
        self.account = account
        self.keychain = keychain
    }

    fileprivate func itemQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ie.klatt.vesta.device-token",
            kSecAttrAccount as String: account,
        ]
    }

    private var query: [String: Any] { itemQuery(account: account) }
    private var pendingQuery: [String: Any] { itemQuery(account: "\(account)-pending-revocations") }
    private var revocationOverflowQuery: [String: Any] { itemQuery(account: "\(account)-revocation-overflow") }

    fileprivate func loadData(_ query: [String: Any]) throws -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw DevicePairingError.storage }
        return data
    }

    fileprivate func saveData(_ data: Data, query: [String: Any]) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.accessibility,
        ]
        let status = keychain.update(query, attributes: attributes)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw DevicePairingError.storage }

        let item = query.merging(attributes) { _, value in value }
        let added = keychain.add(item)
        // The item can appear after the first update reports it missing.
        let result = added == errSecDuplicateItem ? keychain.update(query, attributes: attributes) : added
        guard result == errSecSuccess else { throw DevicePairingError.storage }
    }

    private func removeData(_ query: [String: Any]) throws {
        let status = keychain.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw DevicePairingError.storage }
    }

    func migrateAccessibility() -> Bool {
        var complete = true
        for suffix in Self.itemSuffixes {
            // Only the accessibility changes, so the stored token survives even if a later item fails.
            let status = keychain.update(itemQuery(account: account + suffix),
                                         attributes: [kSecAttrAccessible as String: Self.accessibility])
            if status != errSecSuccess, status != errSecItemNotFound { complete = false }
        }
        return complete
    }

    func load() throws -> StoredReceiptDeviceToken? {
        guard let data = try loadData(query) else { return nil }
        return try JSONDecoder().decode(StoredReceiptDeviceToken.self, from: data)
    }

    func save(_ token: StoredReceiptDeviceToken) throws {
        try saveData(JSONEncoder().encode(token), query: query)
        recordForUAT([token])
    }

    /// UAT build configuration only: hand every device token this store persists (current, pending
    /// revocation, rotation journal, quarantine, untrusted exchange) to scripts/uat.sh, which checks
    /// after the run that hestia reports each one revoked and scans its artifacts for them. A token
    /// that only reaches a side list (e.g. a rotation finishing during sign-out) is still recorded,
    /// so cleanup fails closed instead of missing it.
    private func recordForUAT(_ tokens: [StoredReceiptDeviceToken]) {
        #if VESTA_UAT
        for token in tokens {
            UATSeam.recordDeviceToken(token.credential.token, tokenID: token.credential.tokenID)
        }
        #endif
    }

    func clear() throws {
        try removeData(query)
    }

    func loadPendingRevocations() throws -> [StoredReceiptDeviceToken] {
        guard let data = try loadData(pendingQuery) else { return [] }
        return try JSONDecoder().decode([StoredReceiptDeviceToken].self, from: data)
    }

    func savePendingRevocations(_ tokens: [StoredReceiptDeviceToken]) throws {
        guard !tokens.isEmpty else {
            try removeData(pendingQuery)
            return
        }
        try saveData(JSONEncoder().encode(tokens), query: pendingQuery)
        recordForUAT(tokens)
    }

    func hasPendingRevocationOverflow() throws -> Bool {
        try loadData(revocationOverflowQuery) != nil
    }

    func markPendingRevocationOverflow() throws {
        try saveData(Data([1]), query: revocationOverflowQuery)
    }

    func loadRotationJournal() throws -> [RotationJournalRecord] { try loadRecords("rotation-journal") }
    func saveRotationJournal(_ records: [RotationJournalRecord]) throws {
        try saveRecords(records, "rotation-journal")
        recordForUAT(records.flatMap { [$0.priorToken] + ($0.replacement.map { [$0] } ?? []) })
    }

    func loadRollbackQuarantine() throws -> [StoredReceiptDeviceToken] { try loadRecords("rollback-quarantine") }
    func saveRollbackQuarantine(_ tokens: [StoredReceiptDeviceToken]) throws {
        try saveRecords(tokens, "rollback-quarantine")
        recordForUAT(tokens)
    }

    func loadUntrustedExchangeTokens() throws -> [StoredReceiptDeviceToken] { try loadRecords("untrusted-exchanges") }
    func saveUntrustedExchangeTokens(_ tokens: [StoredReceiptDeviceToken]) throws {
        try saveRecords(tokens, "untrusted-exchanges")
        recordForUAT(tokens)
    }

    func loadDeviceExchangeLimits() throws -> [DeviceExchangeLimit] { try loadRecords("exchange-limits") }
    func saveDeviceExchangeLimits(_ limits: [DeviceExchangeLimit]) throws { try saveRecords(limits, "exchange-limits") }

    private func loadRecords<Record: Decodable>(_ name: String) throws -> [Record] {
        guard let data = try loadData(itemQuery(account: "\(account)-\(name)")) else { return [] }
        return try JSONDecoder().decode([Record].self, from: data)
    }

    private func saveRecords<Record: Encodable>(_ records: [Record], _ name: String) throws {
        let query = itemQuery(account: "\(account)-\(name)")
        if records.isEmpty {
            try removeData(query)
        } else {
            try saveData(JSONEncoder().encode(records), query: query)
        }
    }
}

extension KeychainDeviceTokenStore {
    /// A random per-install suffix for the receipts device name. It lives in a
    /// this-device-only Keychain item, so a backup restored onto another phone
    /// gets its own suffix instead of rotating the original phone's token.
    func deviceNameSuffix() throws -> String {
        let query = itemQuery(account: "\(account)-device-name")
        if let data = try loadData(query) {
            guard let stored = String(data: data, encoding: .utf8), stored.count == 32,
                  stored.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw DevicePairingError.storage }
            return stored
        }
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try saveData(Data(suffix.utf8), query: query)
        return suffix
    }
}
