import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class ReceiptPairing {
    enum Status { case notPaired, paired, pairAgain }
    enum ExchangeReason { case automatic, refresh, manual, ceilingExpansion, retired, presence }
    enum TokenRejection { case retired, rollback }

    private enum ExchangeWrite {
        case replacement(RotationJournalRecord)
        case quarantine(StoredReceiptDeviceToken)
    }

    private static let failedRevocationNotice: LocalizedStringResource =
        "Couldn't reach hestia. Remove this phone in hestia's device list."
    private static let newDeviceNotice: LocalizedStringResource = "This phone was paired as a new device."

    private(set) var status: Status = .notPaired
    private(set) var revocationNotice: LocalizedStringResource?
    /// Why the last device exchange didn't pair this iPhone, when the user has to act on it.
    private(set) var pairingNotice: LocalizedStringResource?
    private(set) var requiresExchangeSignIn = false
    private(set) var showNewDeviceAlert = false
    private(set) var deviceLimit: DeviceExchangeLimit?
    private(set) var hasEvictedPendingRevocations = false
    private var isPairing = false
    /// The exchange in flight asked for presence.report.
    private var isPairingPresence = false
    private var isRevoking = false
    private var isRetryingPendingRevocations = false
    var isBusy: Bool { isPairing || isRevoking }

    private let api: any DevicePairingAPI
    private let store: any DeviceTokenStoring
    private let serverURL: @MainActor () -> URL
    private var sessionStore: CredentialSessionStore?
    private var unauthenticatedOrigin: URL?
    private var authorizationSession: BoundSession?
    private var publishedFeatures: ServerFeatures?
    private var publishedCapabilities: Capabilities?
    private var rollbackSession: BoundSession?
    private var rejectedRequestSession: BoundSession?
    private var exchangeAuthorizationRevision = 0
    private var pairingCancelled = false
    private var detachedRevocations: [StoredReceiptDeviceToken] = []
    private var pendingExchangeWrites: [ExchangeWrite] = []
    /// Exchanged tokens recognized as rolled back whose quarantine persistence threw; kept in memory so
    /// recovery refresh still rotates them instead of stranding the active slot in `.pairAgain`.
    private var pendingRollbackQuarantine: [StoredReceiptDeviceToken] = []
    private var retriedRenewalPriors: Set<String> = []
    private var pendingRetiredPrior: StoredReceiptDeviceToken?
    var renewalRetryEnabled = false
    /// Sessions signed out or replaced by another account while an exchange may still be in flight.
    private var endedSessions: [BoundSession] = []
    /// Set once every device-token item uses the after-first-unlock class (#97).
    private var migratedAccessibility = false
    /// Runs once status refresh finishes if it installed a bearer from the rotation journal.
    @ObservationIgnored var onRecoveredTokenInstall: @MainActor (StoredReceiptDeviceToken) -> Void = { _ in }
    /// Hestia's 0.74 receipt detail cooldowns, one per device session.
    @ObservationIgnored let evidenceDetailCooldown: ReceiptDetailCooldown
    /// The same for receipt group reads.
    @ObservationIgnored let groupDetailCooldown: ReceiptDetailCooldown

    init(api: any DevicePairingAPI = GeneratedDevicePairingAPI(),
         store: any DeviceTokenStoring = KeychainDeviceTokenStore(),
         serverURL: @escaping @MainActor () -> URL = { AppConfig.serverURL },
         evidenceDetailCooldown: ReceiptDetailCooldown? = nil, groupDetailCooldown: ReceiptDetailCooldown? = nil) {
        self.api = api
        self.store = store
        self.serverURL = serverURL
        self.evidenceDetailCooldown = evidenceDetailCooldown ?? ReceiptDetailCooldown()
        self.groupDetailCooldown = groupDetailCooldown ?? ReceiptDetailCooldown()
        refreshDisplayedStatus()
        updateRevocationNotice()
    }

    func refreshStatus() {
        var installedToken: StoredReceiptDeviceToken?
        if !isBusy {
            do {
                try persistPendingExchangeWrites()
                if let session = sessionStore?.currentSnapshot(), supportsExchange(in: session) {
                    try reconcileRotation(for: session) { installedToken = $0 }
                    try restoreDeviceLimit(for: session)
                }
            } catch {
                pairingNotice = DevicePairingError.storage.message
            }
        }
        schedulePendingRevocationRetry()
        refreshDisplayedStatus()
        if let installedToken { onRecoveredTokenInstall(installedToken) }
    }

    /// Re-classes device-token items written before #97, so a locked iPhone can still report presence.
    /// Idempotent and lossless (only the accessibility attribute changes); a locked attempt retries later.
    func migrateStorageAccessibility() {
        guard !migratedAccessibility else { return }
        migratedAccessibility = store.migrateAccessibility()
    }

    func retryInterruptedDetach() {
        if !isBusy { try? persistPendingExchangeWrites() }
        schedulePendingRevocationRetry(interruptedOnly: true)
    }

    private func refreshDisplayedStatus() {
        guard !isBusy, status != .pairAgain else { return }
        if credential(for: server) != nil {
            status = .paired
        } else if let token = try? store.load(), token.retired == true, token.optOutPending != true,
                  isBound(token, to: sessionStore?.currentSnapshot()) {
            status = .pairAgain
        } else {
            status = .notPaired
        }
    }

    /// The installed device token, including one that cannot add receipts.
    /// Settings uses this for Unpair. Receipt capture follows `status`.
    var hasBoundDeviceSlot: Bool {
        activeCredential(for: server, session: sessionStore?.currentSnapshot()) != nil
    }

    func setServerFeatures(_ features: ServerFeatures?, capabilities: Capabilities? = nil,
                           preservePresenceOnlyOnProbeFailure: Bool = false) {
        let session = sessionStore?.currentSnapshot()
        if authorizationSession != session || publishedFeatures != features || publishedCapabilities != capabilities {
            exchangeAuthorizationRevision += 1
        }
        if authorizationSession != session {
            deviceLimit = nil
            pairingNotice = nil
            requiresExchangeSignIn = false
            showNewDeviceAlert = false
            rollbackSession = nil
            rejectedRequestSession = nil
            pendingRetiredPrior = nil
            retriedRenewalPriors.removeAll()
            renewalRetryEnabled = false
            status = .notPaired
        }
        authorizationSession = session
        publishedFeatures = features
        publishedCapabilities = capabilities
        if capabilities != nil, features?.supports(.deviceExchange) == true { rollbackSession = nil }
        if let session, let features, !features.supports(.deviceExchange) {
            let keepStoredPresenceOnly = preservePresenceOnlyOnProbeFailure && hasStoredPresenceToken(for: session)
            if !keepStoredPresenceOnly {
                pendingRetiredPrior = nil
                renewalRetryEnabled = false
            }
            if deviceLimit != nil { pairingNotice = nil }
            deviceLimit = nil
            requiresExchangeSignIn = false
            showNewDeviceAlert = false
            if !keepStoredPresenceOnly {
                do {
                    if let active = try store.load(), active.provenance == .exchanged, active.retired != true,
                       isBound(active, to: session) {
                        do {
                            try moveToRollbackQuarantine(active)
                        } catch {
                            if !pendingRollbackQuarantine.contains(where: active.matchesBearer) {
                                pendingRollbackQuarantine.append(active)
                            }
                            pairingNotice = DevicePairingError.storage.message
                        }
                        status = .pairAgain
                    }
                } catch {
                    pairingNotice = DevicePairingError.storage.message
                }
            }
        }
        refreshDisplayedStatus()
    }

    /// Applies narrowed feature flags during a transient capability failure without
    /// disturbing an active rollback session fence.
    func narrowServerFeatures(_ features: ServerFeatures) {
        if publishedFeatures != features { exchangeAuthorizationRevision += 1 }
        if !features.supports(.deviceExchange) {
            pendingRetiredPrior = nil
            renewalRetryEnabled = false
        }
        publishedFeatures = features
        refreshDisplayedStatus()
    }

    var authorizationRevision: Int { exchangeAuthorizationRevision }

    func pendingRetiredRenewalToken(for session: BoundSession?) -> String? {
        guard let session else { return nil }
        if let active = try? store.load(), active.retired == true,
           isBound(active, to: session), active.provenance == .exchanged {
            return active.optOutPending == true ? nil : active.credential.token
        }
        return pendingRetiredPrior.flatMap {
            isBound($0, to: session) && $0.provenance == .exchanged && $0.optOutPending != true
                ? $0.credential.token : nil
        }
    }

    func hasPendingRetiredRenewal(for session: BoundSession?) -> Bool {
        pendingRetiredRenewalToken(for: session) != nil
    }

    static func isPresenceOnlyToken(_ token: StoredReceiptDeviceToken) -> Bool {
        token.provenance == .exchanged
            && token.actor != nil
            && token.owner == token.actor
            && token.deviceScope == .receipts
            && token.issuedPermissions == [Permission.presenceReport.rawValue]
    }

    func hasStoredPresenceOnlyToken(for session: BoundSession?) -> Bool {
        guard let session, let token = try? store.load() else { return false }
        return isBound(token, to: session) && Self.isPresenceOnlyToken(token)
    }

    /// True when the stored token is bound to `session` and carries `presence.report` (including a former
    /// delegate/budget token not yet rotated under 0.133.0).
    func hasStoredPresenceToken(for session: BoundSession?) -> Bool {
        guard let session, let token = try? store.load() else { return false }
        return isBound(token, to: session) && token.provenance == .exchanged && Self.carriesPresence(token)
    }

    /// Drops an ended presence-only token locally when no 0.133.0 opt-out request is applicable.
    func clearEndedPresenceOnlyToken(for session: BoundSession?) {
        guard let session else { return }
        var cleared = false
        if let stored = try? store.load(), stored.retired == true,
           isBound(stored, to: session), Self.isPresenceOnlyToken(stored) {
            try? store.clear()
            cleared = true
        }
        if let pending = pendingRetiredPrior,
           isBound(pending, to: session), Self.isPresenceOnlyToken(pending) {
            pendingRetiredPrior = nil
            cleared = true
        }
        if cleared, status == .pairAgain, !hasPendingRetiredRenewal(for: session) {
            status = .notPaired
        }
        refreshDisplayedStatus()
    }

    func endedPresenceOnlyToken(for session: BoundSession?) -> StoredReceiptDeviceToken? {
        guard let session else { return nil }
        if let stored = try? store.load(), stored.retired == true,
           isBound(stored, to: session), Self.isPresenceOnlyToken(stored) {
            return stored
        }
        return pendingRetiredPrior.flatMap {
            isBound($0, to: session) && Self.isPresenceOnlyToken($0) ? $0 : nil
        }
    }

    func pendingEndedPresenceOnlyOptOut(for session: BoundSession?) -> StoredReceiptDeviceToken? {
        guard let session, let stored = try? store.load(),
              stored.retired == true, stored.optOutPending == true,
              isBound(stored, to: session), Self.isPresenceOnlyToken(stored) else { return nil }
        return stored
    }

    /// Marks an ended presence-only token for opt-out so it never renews with `presence_opt_in: true` while waiting
    /// to tell hestia to drop any unused renewal successor created before a lost reply.
    @discardableResult
    func markEndedPresenceOnlyOptOut(for session: BoundSession?) -> StoredReceiptDeviceToken? {
        guard let session, let token = endedPresenceOnlyToken(for: session) else { return nil }
        let marked = token.withRetired(true).withOptOutPending(true)
        try? store.save(marked)
        pendingRetiredPrior = nil
        if status == .pairAgain { status = .notPaired }
        refreshDisplayedStatus()
        return (try? store.load()) == marked ? marked : nil
    }

    /// Sends the single 0.133.0 opt-out request for an ended presence-only token so hestia drops any unused renewal
    /// successor created before a lost reply. `403 budget_forbidden` is the expected success answer.
    func dropEndedPresenceOnlySuccessor(session: BoundSession, prior: StoredReceiptDeviceToken,
                                        deviceName: String) async {
        guard !isBusy, sessionStore?.currentSnapshot() == session,
              pendingEndedPresenceOnlyOptOut(for: session) == prior else { return }
        isRevoking = true
        defer {
            isRevoking = false
            refreshDisplayedStatus()
        }
        do {
            let result = try await api.exchange(
                session: session, deviceName: deviceName, priorToken: prior.credential,
                presenceOptIn: false, contractVersion: PresenceOnlyExchangeContract.version
            )
            // Unexpected 200: never install a presence-only token during opt-out; revoke it and clear the ended prior.
            let unexpected = storedExchange(result, server: session.origin)
            try? await revokeLateReplacement(unexpected)
            guard sessionStore?.currentSnapshot() == session, (try? store.load()) == prior else { return }
            try? store.clear()
            pendingRetiredPrior = nil
        } catch DeviceExchangeError.http(403, "budget_forbidden"),
                DeviceExchangeError.http(409, "device_token_prior_invalid") {
            guard sessionStore?.currentSnapshot() == session, (try? store.load()) == prior else { return }
            try? store.clear()
            pendingRetiredPrior = nil
        } catch {
            // Keep the ended token marked `optOutPending` so the next foreground retries it without renewing.
        }
    }

    func dismissNewDeviceAlert() {
        showNewDeviceAlert = false
        if pairingNotice?.key == Self.newDeviceNotice.key { pairingNotice = nil }
    }

    func bindSessionStore(_ store: CredentialSessionStore) {
        sessionStore = store
        refreshDisplayedStatus()
    }

    func setUnauthenticatedOrigin(_ origin: URL?) {
        unauthenticatedOrigin = origin
        refreshDisplayedStatus()
    }

    func credential(for server: URL) -> StoredReceiptDeviceToken? {
        credential(for: server, session: sessionStore?.currentSnapshot())
    }

    func credential(for server: URL, session: BoundSession?) -> StoredReceiptDeviceToken? {
        guard let token = activeCredential(for: server, session: session) else { return nil }
        if token.provenance == .exchanged {
            guard publishedCapabilities?.canUseReceipts != false,
                  token.issuedPermissions?.contains(Permission.budgetReceiptsAdd.rawValue) == true else { return nil }
        } else if let session, supportsExchange(in: session), let publishedCapabilities {
            guard canUseOwnReceipts(publishedCapabilities) else { return nil }
        }
        return token
    }

    private func activeCredential(for server: URL, session: BoundSession?) -> StoredReceiptDeviceToken? {
        guard !isRevoking, status != .pairAgain, OriginMatcher.matches(server, self.server),
              let token = try? store.load(), token.retired != true, OriginMatcher.matches(server, token.server),
              let protected = try? protectsFromUse(token), !protected else { return nil }
        if let sessionStore, sessionStore.currentSnapshot() != session { return nil }
        if sessionStore == nil, session == nil {
            guard token.provenance != .exchanged, token.sessionCommitID == nil else { return nil }
            return token
        }
        if token.provenance == .exchanged {
            guard let session, supportsExchange(in: session),
                  !pendingRollbackQuarantine.contains(where: token.matchesBearer),
                  let rollback = try? store.loadRollbackQuarantine(), !rollback.contains(where: token.matchesBearer) else { return nil }
        }
        return isBound(token, to: session) ? token : nil
    }

    func nativeBudgetCredential(for origin: URL, session: BoundSession?) -> StoredReceiptDeviceToken? {
        guard let session, supportsExchange(in: session),
              let access = BudgetAccess.resolve(enabled: true, features: publishedFeatures, capabilities: publishedCapabilities),
              let token = activeCredential(for: origin, session: session),
              NativeBudgetGate.allowsDevice(token, origin: origin, actor: session.actor, access: access) else { return nil }
        return token
    }

    /// The installed device token when hestia issued it `presence.report` for this session's actor and origin.
    /// Before this launch's capabilities load (a background region wake), the token's own grant decides;
    /// once they load without `presence.report`, nothing reports.
    /// `afterSessionExpiry` accepts the session that a 401 or expiry ended. That is not a logout: the device
    /// token stays valid, so presence keeps reporting with it until the user signs in again or signs out.
    func presenceCredential(for session: BoundSession?, afterSessionExpiry: Bool = false) -> StoredReceiptDeviceToken? {
        guard let session, let actor = session.actor, !actor.isEmpty, !isRevoking, status != .pairAgain,
              let token = try? store.load(), token.retired != true, token.provenance == .exchanged, token.actor == actor,
              token.ownerKey?.isEmpty == false, !token.credential.token.isEmpty,
              token.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true,
              OriginMatcher.matches(token.server, session.origin),
              let protected = try? protectsFromUse(token), !protected,
              !pendingRollbackQuarantine.contains(where: token.matchesBearer),
              let rollback = try? store.loadRollbackQuarantine(), !rollback.contains(where: token.matchesBearer)
        else { return nil }
        // Without a live session, a token staged for revocation belongs to a sign-out or switch that was interrupted.
        // Entries staged by a failed explicit unpair carry `fromExplicitUnpair == true` and do not invalidate the active slot.
        if afterSessionExpiry {
            guard let pending = try? store.loadPendingRevocations(),
                  !pending.contains(where: { token.matchesBearer($0) && $0.fromExplicitUnpair != true })
            else { return nil }
        }
        if let sessionStore {
            let current = sessionStore.currentSnapshot()
            guard current == session || (afterSessionExpiry && current == nil) else { return nil }
        }
        if authorizationSession == session {
            if let publishedFeatures, !publishedFeatures.supports(.deviceExchange) || rollbackSession == session { return nil }
            if let publishedCapabilities, !publishedCapabilities.installation.contains(.presenceReport) { return nil }
        }
        return token
    }

    /// True when the installed token was issued without `presence.report`. A rotation keeps the
    /// token's ceiling, so only Unpair and a fresh pair can add it.
    func boundTokenLacksPresence(for session: BoundSession?) -> Bool {
        guard let session, let token = activeCredential(for: server, session: session) else { return false }
        return token.issuedPermissions?.contains(Permission.presenceReport.rawValue) != true
    }

    func receiptReviewCredential(for origin: URL, session: BoundSession?, enabled: Bool,
                                 requiresMatch: Bool = false,
                                 requiresTransactionSearch: Bool = false,
                                 requiresTransactionPickerV2: Bool = false,
                                 requiresEvidence: Bool = false,
                                 requiresGroupDetail: Bool = false) -> StoredReceiptDeviceToken? {
        guard let session, supportsExchange(in: session),
              ReceiptReviewGate.isEligible(enabled: enabled, capabilities: publishedCapabilities),
              let token = activeCredential(for: origin, session: session),
              ReceiptReviewGate.allowsDevice(token, origin: origin, actor: session.actor,
                                             capabilities: publishedCapabilities),
              !requiresMatch || ReceiptReviewGate.allowsMatching(token, capabilities: publishedCapabilities),
              !requiresTransactionSearch || ReceiptReviewGate.allowsTransactionSearch(
                token, features: publishedFeatures, capabilities: publishedCapabilities
              ),
              !requiresTransactionPickerV2 || ReceiptReviewGate.allowsTransactionPickerV2(
                token, features: publishedFeatures, capabilities: publishedCapabilities
              ),
              !requiresEvidence || ReceiptReviewGate.allowsEvidence(
                token, features: publishedFeatures, capabilities: publishedCapabilities
              ),
              !requiresGroupDetail || publishedFeatures?.receiptDeviceGroupDetail == true
        else { return nil }
        return token
    }

    private func isBound(_ token: StoredReceiptDeviceToken, to session: BoundSession?) -> Bool {
        if let session {
            guard OriginMatcher.matches(token.server, session.origin) else { return false }
        } else {
            guard let unauthenticatedOrigin, OriginMatcher.matches(token.server, unauthenticatedOrigin) else { return false }
        }
        switch token.provenance {
        case .legacyCodeRedeem:
            if let session { return session.commitID.map(token.isCodeBound(to:)) ?? false }
            return token.sessionCommitID == nil
        case .legacyPasswordLogin, .legacyMigrated1x:
            return token.actor == session?.actor
        case .exchanged:
            return session?.actor != nil && token.actor == session?.actor && token.ownerKey?.isEmpty == false
        }
    }

    /// Called only after the old backend bearer has verified at its saved origin.
    func bindLegacyCredential(origin: URL, actor: String?) throws {
        guard let active = try store.load(), active.provenance == .legacyMigrated1x,
              active.actor == nil, let actor, OriginMatcher.matches(origin, active.server) else { return }
        try store.save(active.withScope(actor: actor))
    }

    /// A same-origin reset saves the previously verified actor before clearing auth.
    /// The credential itself still has no verified actor or owner.
    func prepareCodeReauthentication(from session: BoundSession?) throws {
        guard let session, let actor = session.actor, let commitID = session.commitID,
              let active = try store.load(), active.provenance == .legacyCodeRedeem,
              isBound(active, to: session) else { return }
        try store.removePendingRevocation(active)
        let handoff = ReceiptCodeSessionHandoff(actor: actor, previousCommitID: commitID)
        try store.save(active.withScope(actor: nil, sessionCommitID: commitID, codeSessionHandoff: handoff))
    }

    func prepareForLogin(from old: BoundSession?, to new: BoundSession) throws -> StoredReceiptDeviceToken? {
        guard let active = try store.load() else { return nil }
        if active.retired == true {
            let sessionChanged = old.map { !OriginMatcher.matches($0.origin, new.origin) || $0.actor != new.actor } ?? false
            let deviceOriginChanged = !OriginMatcher.matches(active.server, new.origin)
            let deviceActorChanged = active.actor.map { $0 != new.actor } ?? false
            // An expired slot holds no live quorum vote on hestia: clear locally after commit without queuing revoke.
            return (sessionChanged || deviceOriginChanged || deviceActorChanged) ? active : nil
        }
        let alreadyStaged = try store.loadPendingRevocations().contains {
            active.matchesBearer($0) && $0.fromExplicitUnpair != true
        }
        if alreadyStaged, !isBound(active, to: old), try !isReservedForRotation(active) {
            // Finish a previous reset before the replacement session can make
            // the pending credential usable again (for example for the same actor).
            return try finishActiveDetachment(active)
        }
        if active.provenance == .legacyCodeRedeem, try retainCodeCredential(active, from: old, to: new) { return nil }

        let sessionChanged = old.map { !OriginMatcher.matches($0.origin, new.origin) || $0.actor != new.actor } ?? false
        let deviceOriginChanged = !OriginMatcher.matches(active.server, new.origin)
        let deviceActorChanged = active.actor.map { $0 != new.actor } ?? false
        guard sessionChanged || deviceOriginChanged || deviceActorChanged || active.provenance == .legacyCodeRedeem
        else { return nil }
        return try stageActiveDetachment(active)
    }

    private func retainCodeCredential(_ active: StoredReceiptDeviceToken, from old: BoundSession?, to new: BoundSession) throws -> Bool {
        guard let actor = new.actor, let newCommitID = new.commitID,
              OriginMatcher.matches(active.server, new.origin) else { return false }
        let previousCommitID: UUID
        if let old {
            guard old.actor == actor, let oldCommitID = old.commitID, isBound(active, to: old) else { return false }
            previousCommitID = oldCommitID
        } else {
            guard let handoff = active.codeSessionHandoff, handoff.actor == actor else { return false }
            previousCommitID = handoff.previousCommitID
        }
        // Both IDs belong to the same verified actor and origin. Keeping the old
        // binding usable lets a failed authoritative write leave the old session intact.
        try store.removePendingRevocation(active)
        let handoff = ReceiptCodeSessionHandoff(actor: actor, previousCommitID: previousCommitID)
        try store.save(active.withScope(actor: nil, sessionCommitID: newCommitID, codeSessionHandoff: handoff))
        return true
    }

    func currentActiveToken() throws -> StoredReceiptDeviceToken? {
        guard let token = try store.load(), token.retired != true else { return nil }
        return token
    }

    func confirmTokenAccepted(_ token: StoredReceiptDeviceToken) {
        guard let active = try? store.load(), active.retired != true, active.matchesBearer(token),
              active.renewalPrior != nil else { return }
        try? store.save(active.withRenewalPrior(nil))
    }

    func withdrawalRotationPrior(for binding: PresenceBinding) throws -> StoredReceiptDeviceToken? {
        let account = BoundSession(origin: binding.origin, actor: binding.actor, token: "")
        return try matchingRotation(for: account, active: store.load())?.priorToken
    }

    /// When the slot or the current grants leave no budget scope to rotate into, give up the
    /// exact bearer using the same durable revocation queue as Unpair.
    func revokeUnrotatablePresenceWithdrawal(for binding: PresenceBinding, prior: StoredReceiptDeviceToken) async throws {
        guard !isBusy else { return }
        let account = BoundSession(origin: binding.origin, actor: binding.actor, token: "")
        let active = try store.load()
        guard let record = try matchingRotation(for: account, active: active),
              record.priorToken == prior, record.replacement == nil else { return }
        let grants = publishedCapabilities.map { sameLedgerDeviceGrants(for: prior, capabilities: $0) }
        guard Self.carriesPresence(prior),
              prior.issuedPermissions == [Permission.presenceReport.rawValue]
                || grants?.isEmpty == true else { return }
        try store.addPendingRevocation(prior, preservingExisting: true)
        if active?.matchesBearer(prior) == true { try store.clear() }
        try removeRollbackToken(prior)
        try removeRotation(record)
        try await revokeDetached(prior, onlyIfPending: true)
    }

    /// Save the full issuing credential for exact revocation before clearing
    /// the active slot. A crash after either operation leaves a copy for cleanup.
    func detachActive(_ expected: StoredReceiptDeviceToken?, fromExplicitUnpair: Bool = false) throws -> StoredReceiptDeviceToken? {
        try finishActiveDetachment(stageActiveDetachment(expected, fromExplicitUnpair: fromExplicitUnpair))
    }

    func stageActiveDetachment(_ expected: StoredReceiptDeviceToken?, fromExplicitUnpair: Bool = false) throws -> StoredReceiptDeviceToken? {
        guard let expected, try store.load() == expected else { return nil }
        // A scoped journal already holds this bearer. A session switch must not
        // revoke proof that may be needed to recover a lost exchange response.
        guard try !isReservedForRotation(expected) else { return nil }
        if expected.provenance == .exchanged, exchangeKnownUnavailable(at: expected.server) {
            try moveToRollbackQuarantine(expected)
            return nil
        }
        let staged = fromExplicitUnpair ? expected.withExplicitUnpair(true) : expected.withExplicitUnpair(nil)
        try store.addPendingRevocation(staged, preservingExisting: true)
        return expected
    }

    /// False only when no token, installed or still being exchanged, could report presence.
    var mayReportPresence: Bool {
        guard !isPairingPresence, pendingExchangeWrites.isEmpty else { return true }
        do {
            var tokens = try store.loadRotationJournal().flatMap { [$0.priorToken, $0.replacement] }
            tokens.append(try store.load())
            return tokens.compactMap { $0 }.contains(where: Self.carriesPresence)
        } catch {
            return true
        }
    }

    /// Undoes the staging of a session change that did not commit, for the account that stays.
    func keepPresenceCredential(for binding: PresenceBinding) throws {
        guard let active = try store.load(), Self.carriesPresence(active), active.actor == binding.actor,
              OriginMatcher.matches(active.server, binding.origin) else { return }
        try store.removePendingRevocation(active)
    }

    func finishStagedDetachment(_ expected: StoredReceiptDeviceToken?) -> StoredReceiptDeviceToken? {
        do {
            return try finishActiveDetachment(expected)
        } catch {
            // The full credential is already in the pending list. A later retry
            // can clear the duplicate active item and revoke it.
            revocationNotice = DevicePairingError.storage.message
            return nil
        }
    }

    private func finishActiveDetachment(_ expected: StoredReceiptDeviceToken?) throws -> StoredReceiptDeviceToken? {
        pairingCancelled = true
        status = .notPaired
        pairingNotice = nil
        requiresExchangeSignIn = false
        showNewDeviceAlert = false
        do {
            guard let expected, try !isReservedForRotation(expected) else { return nil }
            if try store.load() == expected {
                try store.clear()
                pendingRetiredPrior = nil
            }
            return expected
        } catch {
            refreshDisplayedStatus()
            throw DevicePairingError.storage
        }
    }

    /// hestia rotates the token of an unrevoked device with the same name, so
    /// the name stays stable for this install and differs between two iPhones.
    static var deviceName: String {
        get throws {
            let suffix = try KeychainDeviceTokenStore().deviceNameSuffix()
            return "\(UIDevice.current.model) \(suffix.prefix(12))"
        }
    }

    /// The backend pairing requests go to right now.
    var server: URL { sessionStore?.currentSnapshot()?.origin ?? unauthenticatedOrigin ?? serverURL() }

    /// Called where a 429 on the 0.74 receipt detail is first mapped, before any screen can discard it.
    func recordEvidenceDetailRateLimit(
        _ retryAfter: TimeInterval?, for scope: ReceiptSessionScope, sessionCommitID: UUID?
    ) {
        evidenceDetailCooldown.record(retryAfter, for: scope, sessionCommitID: sessionCommitID)
    }

    /// The same for a 429 on a receipt group read.
    func recordGroupDetailRateLimit(
        _ retryAfter: TimeInterval?, for scope: ReceiptSessionScope, sessionCommitID: UUID?
    ) {
        groupDetailCooldown.record(retryAfter, for: scope, sessionCommitID: sessionCommitID)
    }

    func clearDetailCooldowns() {
        evidenceDetailCooldown.clear()
        groupDetailCooldown.clear()
    }

    func unpair() async throws {
        try await detachAndRevoke { try self.currentActiveToken() }
    }

    /// Unpairs only `expected`, the credential the user confirmed. When the stored credential has been
    /// replaced since (an exchange or a scope change), nothing is detached or revoked: the newer
    /// credential was never the one the user agreed to remove.
    /// `onDetached` runs once the credential has left this iPhone, before the revocation is awaited.
    func unpair(expected: StoredReceiptDeviceToken, onDetached: @MainActor () -> Void = {}) async throws {
        try await detachAndRevoke({ expected }, onDetached: onDetached)
    }

    private func detachAndRevoke(_ target: () throws -> StoredReceiptDeviceToken?,
                                 onDetached: @MainActor () -> Void = {}) async throws {
        guard !isRevoking else { return }
        isRevoking = true
        defer {
            isRevoking = false
            refreshDisplayedStatus()
        }
        do {
            let active = try target()
            if let active, try currentActiveToken() != active { return }
            if let active, !isPairing { try releaseFromRotation(active) }
            if let active, try isReservedForRotation(active) {
                // A rotation still reserves the token's slot. Leave any in-flight exchange alone
                // and report the unpair as failed so its outcome or recovery can keep it usable.
                throw DevicePairingError.storage
            }
            pairingCancelled = true
            let alreadyPending = try active.map { token in
                try store.loadPendingRevocations().contains {
                    token.matchesBearer($0) && $0.fromExplicitUnpair != true
                }
            } ?? false
            let detached: StoredReceiptDeviceToken?
            do {
                detached = try detachActive(active, fromExplicitUnpair: true)
            } catch {
                if let active, !alreadyPending {
                    let stillActive: Bool
                    do {
                        stillActive = try currentActiveToken() == active
                    } catch {
                        stillActive = true
                    }
                    if stillActive {
                        try? store.removePendingRevocation(active)
                    }
                }
                throw error
            }
            // Only once the credential has left the active slot: a kept credential keeps its deadline.
            if occupantLeftActiveSlot(active) { clearDetailCooldowns() }
            if detached == nil, let active, try currentActiveToken() == active {
                // A rotation still reserves the token's slot. Its outcome, or its recovery, can make it usable again.
                throw DevicePairingError.storage
            }
            onDetached()
            if let detached { try await revokeDetached(detached) }
        } catch {
            throw DevicePairingError.storage
        }
    }

    /// A token that a rotation reserves in the journal is not detached. Settles the two states that leave it usable:
    /// a rotation that was never sent, and one that installed `active` but could not clean up. Throws when that can't
    /// be stored, so the unpair is reported as failed. A rotation with an unknown outcome stays for recovery, which can
    /// bring the pairing back, so that unpair is reported as failed too.
    private func releaseFromRotation(_ active: StoredReceiptDeviceToken) throws {
        for record in try store.loadRotationJournal() {
            if record.state == .intent, record.priorToken.matchesBearer(active) {
                try removeRotation(record)
            } else if record.state == .replaced, let replacement = record.replacement, replacement.matchesBearer(active) {
                try removeSupersededRotations(after: record, replacement: replacement)
            }
        }
    }

    private func occupantLeftActiveSlot(_ expected: StoredReceiptDeviceToken?) -> Bool {
        guard let expected else { return true }
        do {
            return try currentActiveToken() != expected
        } catch {
            // Treat an unreadable slot as still occupied so a transient read failure never drops a 429 deadline.
            return false
        }
    }

    func revokeDetached(_ token: StoredReceiptDeviceToken, onlyIfPending: Bool = false) async throws {
        if onlyIfPending, try !store.loadPendingRevocations().contains(where: token.matchesBearer) { return }
        guard try canRevokeDetached(token), !hasInFlightRevoke(for: token) else { return }
        // A presence-only token is issued only at 0.133.0, where hdt1 self-revoke stays enabled even when
        // budget/receipt HTTP is off (and another account signed in afterwards may never have probed 0.133.0).
        let skipRollbackQuarantine = Self.isPresenceOnlyToken(token)
            && publishedFeatures?.supportsPresenceOnlyDeviceExchange != false
        if token.provenance == .exchanged, !skipRollbackQuarantine, exchangeKnownUnavailable(at: token.server) {
            try moveToRollbackQuarantine(token)
            updateRevocationNotice()
            return
        }
        // Claim the slot before yielding to the transport. Exchange checks this same claim before sending proof.
        detachedRevocations.append(token)
        defer { detachedRevocations.removeAll { $0 == token } }
        do {
            try await api.revoke(token.credential, server: token.server)
        } catch {
            if !Self.revocationCompleted(error) {
                if try canRevokeDetached(token) { try store.addPendingRevocation(token) }
                updateRevocationNotice()
                return
            }
        }
        try store.removePendingRevocation(token)
        updateRevocationNotice()
    }

    private func canRevokeDetached(_ token: StoredReceiptDeviceToken) throws -> Bool {
        if let active = try store.load(), active.matchesDevice(token) { return false }
        return try !isReservedForRotation(token)
    }

    private func hasInFlightRevoke(for token: StoredReceiptDeviceToken) -> Bool {
        detachedRevocations.contains(where: token.matchesDevice)
    }

    private func schedulePendingRevocationRetry(interruptedOnly: Bool = false) {
        guard !isRetryingPendingRevocations, !isPairing,
              var pending = pendingRevocationsRequiringCleanup() else { return }
        guard !pending.isEmpty else {
            updateRevocationNotice()
            return
        }
        // Without a session nothing else retries the rest, such as a revoke that failed offline at sign-out.
        if interruptedOnly, sessionStore?.currentSnapshot() != nil {
            guard let active = try? store.load(), sessionStore != nil,
                  !isBound(active, to: sessionStore?.currentSnapshot()) else { return }
            pending = pending.filter { $0.matchesBearer(active) }
        }
        guard !pending.isEmpty else { return }
        revocationNotice = Self.failedRevocationNotice
        isRetryingPendingRevocations = true
        Task { [weak self] in
            await self?.retryPendingRevocations(pending)
        }
    }

    private func retryPendingRevocations(_ pending: [StoredReceiptDeviceToken]) async {
        defer { isRetryingPendingRevocations = false }
        for token in pending {
            do {
                guard let current = try store.loadPendingRevocations().first(where: token.matchesBearer),
                      try !isReservedForRotation(current), !hasInFlightRevoke(for: current) else { continue }
                if let active = try store.load(), active.matchesDevice(current) {
                    if current.fromExplicitUnpair == true, active.matchesBearer(current) {
                        // A failed explicit unpair left this entry after clear and rollback failed;
                        // clean up the orphaned pending entry without revoking the still-active bearer,
                        // even across an app relaunch.
                        try store.removePendingRevocation(current)
                        updateRevocationNotice()
                        continue
                    }
                    // A staged detach must leave the old credential alone while its
                    // session is still authoritative (for example after a failed reset).
                    guard active.matchesBearer(current), sessionStore != nil,
                          !isBound(active, to: sessionStore?.currentSnapshot()) else { continue }
                    guard try finishActiveDetachment(active) != nil else { continue }
                }
                try await revokeDetached(current, onlyIfPending: true)
            } catch {
                revocationNotice = DevicePairingError.storage.message
                return
            }
        }
        updateRevocationNotice()
    }

    private func updateRevocationNotice() {
        guard let pending = pendingRevocationsRequiringCleanup() else { return }
        if let evicted = try? store.hasPendingRevocationOverflow() { hasEvictedPendingRevocations = evicted }
        revocationNotice = pending.isEmpty && !hasEvictedPendingRevocations ? nil : Self.failedRevocationNotice
    }

    private func pendingRevocationsRequiringCleanup() -> [StoredReceiptDeviceToken]? {
        guard let pending = try? store.loadPendingRevocations() else { return nil }
        guard !pending.isEmpty, let sessionStore, let active = try? store.load(),
              isBound(active, to: sessionStore.currentSnapshot()) else { return pending }
        // Staging is durable before the session write. Until the old binding is
        // gone, its active credential still belongs to the current session.
        return pending.filter { !active.matchesBearer($0) }
    }

    private static func revocationCompleted(_ error: any Error) -> Bool {
        if case .http(401, let code) = error as? DeviceRevocationError {
            return code == "device_token_expired" || code == "device_token_revoked"
        }
        let receiptError = ReceiptError.wrap(error)
        return receiptError == .expiredDeviceToken || receiptError == .revokedDeviceToken
    }

    func invalidate(_ used: StoredReceiptDeviceToken) {
        _ = handleTokenRejection(used, status: 401, code: "device_token_revoked")
    }

    /// Apply a withdrawal only to the bearer that made it. Nil permissions mean it was revoked.
    func applyPresenceWithdrawal(_ used: StoredReceiptDeviceToken, remaining: [String]?) throws -> Bool {
        guard !isBusy, try store.load() == used, try !protectsFromUse(used) else { return false }
        guard let remaining else {
            return handleTokenRejection(used, status: 401, code: "device_token_revoked") == .retired
        }
        let ceiling = Set(remaining.compactMap(Permission.init(rawValue:)))
            .intersection(Permission.deviceEligibleIDs).map(\.rawValue).sorted()
        try store.save(.init(server: used.server, provenance: used.provenance, actor: used.actor,
                             owner: used.owner, ownerKey: used.ownerKey, issuedPermissions: remaining,
                             lastUsableCeiling: ceiling, deviceScope: used.deviceScope, credential: used.credential))
        refreshDisplayedStatus()
        return true
    }
}

extension ReceiptPairing {
    /// True when this call installed or replaced the device token.
    /// `didInstall` runs after an exchange result is saved, even when later cleanup throws.
    @discardableResult
    func exchange(session: BoundSession, capabilities: Capabilities, deviceName: String,
                  nativeBudgetEnabled: Bool = false, receiptReviewEnabled: Bool = false,
                  reason: ExchangeReason = .automatic,
                  deniedCredential: StoredReceiptDeviceToken? = nil,
                  presenceOptIn: Bool = false,
                  allowRollbackPresence: Bool = true,
                  withdrawingPresence: Bool = false,
                  replacePresence: Bool = false,
                  presenceConsent: @MainActor () -> Bool = { true },
                  allowEndedPrior: Bool = false,
                  endedPresenceAllowed: Bool = true,
                  presenceOnly: Bool = false,
                  onPresenceDropped: @MainActor (StoredReceiptDeviceToken) -> Void = { _ in },
                  didInstall: @MainActor (StoredReceiptDeviceToken) -> Void = { _ in }) async throws -> Bool {
        guard !isBusy, let actor = session.actor, !actor.isEmpty,
              sessionStore?.currentSnapshot() == session, supportsExchange(in: session),
              capabilities.user == nil || capabilities.user == actor,
              publishedCapabilities.map({ $0 == capabilities }) ?? true else { return false }
        // `presenceOptIn` is the user's persisted intent (used to keep presence.report on an already-enrolled
        // rotation). A fresh pair additionally requires `presenceConsent()` (Always + Home, respecting unpair)
        // and a presence.report grant (hestia rejects the key before 0.90.0, which never grants it): issuing
        // presence.report enrolls this iPhone in the household quorum, where a silent device blocks auto-arm.
        let wantsPresence = presenceOptIn && capabilities.installation.contains(.presenceReport)
        let canEnrollFresh = wantsPresence && presenceConsent()
        // Opting out by rotation returns 403 for presence-only accounts; callers revoke the token instead.
        if presenceOnly && !presenceOptIn { return false }
        let exchangeVersion = presenceOnly ? PresenceOnlyExchangeContract.version : nil
        let renewalVersion = presenceOnly ? PresenceOnlyExchangeContract.version : DeviceRenewalContract.version
        let storedBeforeReconcile = try? store.load()
        let hasPresencePrior = storedBeforeReconcile.map {
            $0.optOutPending != true && isBound($0, to: session) && $0.provenance == .exchanged && Self.carriesPresence($0)
        } == true
            || pendingRetiredPrior.map {
                $0.optOutPending != true && isBound($0, to: session) && $0.provenance == .exchanged && Self.carriesPresence($0)
            } == true
            || (try? matchingRotation(for: session, active: storedBeforeReconcile)).map {
                Self.carriesPresence($0.priorToken)
            } == true
            || (try? store.loadRollbackQuarantine().contains {
                isBound($0, to: session) && Self.carriesPresence($0)
            }) == true
            || pendingRollbackQuarantine.contains {
                isBound($0, to: session) && Self.carriesPresence($0)
            }
        let budgetEligible = NativeBudgetGate.isEligible(enabled: nativeBudgetEnabled, features: publishedFeatures,
                                                         capabilities: capabilities)
        let reviewEligible = ReceiptReviewGate.isEligible(enabled: receiptReviewEnabled, capabilities: capabilities)
        // Consent gates fresh issuance only; an already-enrolled presence-only phone keeps rotating/renewing without Always.
        // Background automatic/refresh runs renew or rotate an existing token, never enroll a brand-new presence-only one.
        let allowFreshForPresenceOnly = reason == .manual || reason == .presence
        let mayExchange = capabilities.canUseReceipts || budgetEligible
            || (replacePresence && canEnrollFresh)
            || (presenceOnly && ((allowFreshForPresenceOnly && canEnrollFresh) || (wantsPresence && hasPresencePrior)))
        guard mayExchange || withdrawingPresence else { return false }
        let retryingRejectedRequest = rejectedRequestSession == session
        if retryingRejectedRequest, reason != .manual, reason != .refresh { return false }

        try persistPendingExchangeWrites()
        do {
            // A journaled token can predate a withdrawal. Notify after reconciling its local status.
            var recoveredToken: StoredReceiptDeviceToken?
            defer { if let recoveredToken { onRecoveredTokenInstall(recoveredToken) } }
            try reconcileRotation(for: session) { recoveredToken = $0 }
        }
        try restoreDeviceLimit(for: session)

        let active = try store.load()
        let retiredCandidate = active.flatMap { token in
            token.retired == true && token.optOutPending != true
                && isBound(token, to: session) && token.provenance == .exchanged ? token : nil
        } ?? pendingRetiredPrior.flatMap { token in
            token.optOutPending != true && isBound(token, to: session) && token.provenance == .exchanged ? token : nil
        }
        let usesRetiredRenewal = reason == .retired || reason == .automatic || reason == .refresh
        let retiredPrior = (usesRetiredRenewal && allowEndedPrior) ? retiredCandidate : nil
        if usesRetiredRenewal && !allowEndedPrior, retiredCandidate != nil { pendingRetiredPrior = nil }
        guard deviceLimit == nil || reason == .manual || reason == .retired || reason == .presence
            || retiredPrior != nil else { return false }
        let journal = try matchingRotation(for: session, active: active)
        guard mayExchange || journal != nil else { return false }
        let hasUnattributedActive = active.map {
            $0.provenance == .legacyMigrated1x && $0.actor == nil && OriginMatcher.matches($0.server, session.origin)
        } ?? false
        let hasOwnReceipts = canUseOwnReceipts(capabilities)
        let ownBudgetEligible = BudgetAccess.resolve(
            enabled: nativeBudgetEnabled, features: publishedFeatures, capabilities: capabilities
        )?.role == .owner
        let selfSlotEligible = hasOwnReceipts || ownBudgetEligible
        let knownOwner = hasOwnReceipts || ownBudgetEligible
        if let retiredPrior, journal == nil {
            guard !hasInFlightRevoke(for: retiredPrior) else { return false }
            let revision = exchangeAuthorizationRevision
            let renewalOptIn = wantsPresence && Self.carriesPresence(retiredPrior) && endedPresenceAllowed
            isPairing = true
            isPairingPresence = renewalOptIn
            pairingCancelled = false
            defer {
                isPairing = false
                isPairingPresence = false
                refreshDisplayedStatus()
            }
            pairingNotice = nil
            requiresExchangeSignIn = false
            rejectedRequestSession = nil
            var expectedActive = active
            if expectedActive == nil {
                let persistedPrior = retiredPrior.withRetired(true)
                try store.save(persistedPrior)
                expectedActive = persistedPrior
                pendingRetiredPrior = nil
            }
            let result: ExchangedDeviceToken
            do {
                result = try await api.exchange(
                    session: session, deviceName: deviceName, priorToken: retiredPrior.credential,
                    presenceOptIn: renewalOptIn, contractVersion: renewalVersion
                )
            } catch {
                guard isCurrentExchange(session, revision: revision), try store.load() == expectedActive else {
                    throw CancellationError()
                }
                let isPriorInvalid: Bool
                switch error as? DeviceExchangeError {
                case .http(409, "device_token_prior_invalid"): isPriorInvalid = true
                case .http(403, "budget_forbidden") where presenceOnly: isPriorInvalid = true
                default: isPriorInvalid = false
                }
                if isPriorInvalid {
                    pendingRetiredPrior = nil
                    if Self.carriesPresence(retiredPrior) { onPresenceDropped(retiredPrior) }
                    if expectedActive?.retired == true { try store.clear() }
                    isPairingPresence = false
                    if presenceOnly {
                        status = .notPaired
                        return false
                    }
                    try await issueFresh(session: session, actor: actor, deviceName: deviceName, isOwner: knownOwner,
                                         invalidPrior: nil, revision: revision, startingActive: store.load(),
                                         presenceOptIn: false, contractVersion: exchangeVersion,
                                         presenceOnly: false, didInstall: didInstall)
                    return true
                }
                recordRequestRejection(error, session: session)
                try reportExchangeError(error, session: session, actor: actor, deviceName: deviceName,
                                        prior: retiredPrior,
                                        isOwner: knownOwner && (retiredPrior.owner ?? actor) == actor)
                throw error
            }
            let replacement = storedExchange(result, server: session.origin)
            guard isCurrentExchange(session, revision: revision),
                  try matchesActiveSlot(expectedActive, retaining: replacement) else {
                try quarantineUntrusted(replacement)
                if endedSessions.contains(session), Self.carriesPresence(replacement),
                   validExchange(replacement, actor: actor) {
                    try? await revokeLateReplacement(replacement)
                }
                throw CancellationError()
            }
            guard validExchange(replacement, actor: actor, presenceOnly: presenceOnly),
                  OriginMatcher.matches(replacement.server, retiredPrior.server),
                  ownerKeyMatches(replacement, priorOwnerKey: retiredPrior.ownerKey,
                                  priorOwner: retiredPrior.owner, actor: actor,
                                  presenceOnly: presenceOnly) else {
                try quarantineUntrusted(replacement)
                throw invalidExchangeResponse()
            }
            do {
                try store.save(replacement.withRenewalPrior(StoredDeviceRenewalPrior(retiredPrior)))
            } catch {
                try? quarantineUntrusted(replacement)
                throw DevicePairingError.storage
            }
            pendingRetiredPrior = nil
            if renewalOptIn && !Self.carriesPresence(replacement) {
                onPresenceDropped(replacement)
            }
            didInstall(replacement)
            status = .paired
            pairingNotice = nil
            requiresExchangeSignIn = false
            try clearDeviceLimit(for: session)
            return true
        }
        let eligibleActive = active.flatMap { token in
            token.retired != true && isBound(token, to: session) && (token.provenance == .exchanged || selfSlotEligible) ? token : nil
        }
        // A rotation cannot add presence.report, so turning reporting on replaces a token without it.
        let needsFreshPresenceOnly = presenceOnly && canEnrollFresh && eligibleActive == nil
        let replacesForPresence = canEnrollFresh && journal == nil
            && (replacePresence || (reason == .presence && eligibleActive.map(Self.carriesPresence) == false))
        // A rotation intersects issued_permissions, so upgrading a presence-only token to receipts/budget needs a fresh issue.
        let replacesPresenceOnlyForLedger = !presenceOnly && reason == .manual && !replacesForPresence && journal == nil
            && (capabilities.canUseReceipts || budgetEligible)
            && eligibleActive.map(Self.isPresenceOnlyToken) == true
        if replacesPresenceOnlyForLedger && wantsPresence && !presenceConsent() { return false }
        if reason == .presence, !replacesForPresence, !needsFreshPresenceOnly { return false }
        let prior: StoredReceiptDeviceToken?
        let priorFromRollback: Bool
        if replacesForPresence || replacesPresenceOnlyForLedger {
            (prior, priorFromRollback) = (nil, false)
        } else if reason == .manual, hasUnattributedActive {
            (prior, priorFromRollback) = (nil, false)
        } else if let journal {
            (prior, priorFromRollback) = (journal.priorToken, false)
        } else if reason == .retired || (usesRetiredRenewal && active?.retired == true) {
            (prior, priorFromRollback) = (nil, false)
        } else if let eligibleActive {
            (prior, priorFromRollback) = (eligibleActive, false)
        } else {
            let persisted = try store.loadRollbackQuarantine().last { isBound($0, to: session) }
            let quarantined = persisted ?? pendingRollbackQuarantine.last { isBound($0, to: session) }
            (prior, priorFromRollback) = (quarantined, quarantined != nil)
        }
        if let prior, hasInFlightRevoke(for: prior) { return false }
        // Same-slot rotation keeps this token's ledger. Request a scope only when
        // that ledger can grant it, so an own-ledger budget.view grant does not
        // rotate a delegated receipts token on every refresh.
        if journal == nil, let eligibleActive, eligibleActive.provenance == .exchanged,
           !retryingRejectedRequest, reason == .automatic || reason == .refresh,
           try !isInRollbackQuarantine(eligibleActive),
           !needsSameLedgerScopeUpgrade(eligibleActive, capabilities: capabilities,
                                        budgetEligible: budgetEligible, reviewEligible: reviewEligible),
           !(Self.carriesPresence(eligibleActive) && !presenceOptIn && !withdrawingPresence) { return false }
        if reason == .ceilingExpansion {
            // A pending journal is recovered by the normal exchange path. A 403
            // rotates only when this same bearer is still active and selected,
            // and only for a grant outside that token's ceiling.
            guard journal == nil, let active, let prior else { return false }
            guard prior.matchesBearer(active), prior.ownerKey == active.ownerKey else { return false }
            if let deniedCredential {
                guard prior.matchesBearer(deniedCredential), prior.ownerKey == deniedCredential.ownerKey else { return false }
            }
            if prior.provenance == .exchanged {
                let ceiling = Set((prior.lastUsableCeiling ?? []).compactMap(Permission.init(rawValue:)))
                guard !sameLedgerDeviceGrants(for: prior, capabilities: capabilities).isSubset(of: ceiling) else { return false }
            }
        }
        if hasUnattributedActive, prior == nil, reason != .manual {
            // Wait for an explicit pairing tap before replacing a record with no actor binding.
            return false
        }

        let revision = exchangeAuthorizationRevision
        let priorIsQuarantined: Bool
        if priorFromRollback {
            priorIsQuarantined = true
        } else if let prior {
            priorIsQuarantined = try isInRollbackQuarantine(prior)
        } else {
            priorIsQuarantined = false
        }
        let rotationOptIn = prior.map {
            wantsPresence && Self.carriesPresence($0) && (!priorIsQuarantined || allowRollbackPresence)
        } ?? false
        isPairing = true
        isPairingPresence = prior != nil ? rotationOptIn : canEnrollFresh
        pairingCancelled = false
        defer {
            isPairing = false
            isPairingPresence = false
            refreshDisplayedStatus()
        }
        pairingNotice = nil
        requiresExchangeSignIn = false

        if let prior {
            let record = journal ?? RotationJournalRecord(state: .intent, server: session.origin,
                capturedActor: actor, expectedOwnerKey: prior.ownerKey, slotTokenID: prior.credential.tokenID,
                priorToken: prior)
            let isRetry = record.state == .outcomeUnknown
            if !isRetry {
                try saveRotation(record)
                try saveRotation(record.transitioning(to: .sent))
            }

            let result: ExchangedDeviceToken
            rejectedRequestSession = nil
            do {
                // A rotation keeps presence.report only with the intent on and the prior token carrying it.
                // Without the key hestia drops the grant and unenrolls this iPhone (toggle off).
                result = try await api.exchange(session: session, deviceName: deviceName, priorToken: prior.credential,
                                                presenceOptIn: rotationOptIn, contractVersion: exchangeVersion)
            } catch {
                guard isCurrentExchange(session, revision: revision), try store.load() == active else {
                    try saveRotation(record.transitioning(to: .outcomeUnknown))
                    throw CancellationError()
                }
                if case .http(409, "device_token_prior_invalid") = error as? DeviceExchangeError {
                    // The server has explicitly rejected the proof. Keep its full
                    // bearer in hand for exact cleanup after a distinct fresh success.
                    try discardInvalidPrior(record)
                    guard mayExchange else { return false }
                    let fallbackOptIn = wantsPresence && presenceConsent()
                    if presenceOnly && !fallbackOptIn { return false }
                    isPairingPresence = fallbackOptIn
                    try await issueFresh(session: session, actor: actor, deviceName: deviceName, isOwner: knownOwner,
                                         invalidPrior: prior, revision: revision, startingActive: store.load(),
                                         presenceOptIn: fallbackOptIn, contractVersion: exchangeVersion,
                                         presenceOnly: presenceOnly, didInstall: didInstall)
                    return true
                }
                recordRequestRejection(error, session: session)
                try preserveRotation(after: error, record: record, fromUnknown: isRetry)
                try reportExchangeError(error, session: session, actor: actor, deviceName: deviceName,
                                        prior: prior, isOwner: knownOwner && (prior.owner ?? actor) == actor)
                throw error
            }

            let replacement = storedExchange(result, server: session.origin)
            guard isCurrentExchange(session, revision: revision),
                  try matchesActiveSlot(active, retaining: replacement) else {
                try quarantineUntrusted(replacement)
                if endedSessions.contains(session), Self.carriesPresence(replacement),
                   validReplacement(replacement, for: record, presenceOnly: presenceOnly,
                                    requireLivePresenceGrant: false) {
                    // hestia committed a presence rotation after sign-out: revoke exactly the replacement it
                    // issued, so the device does not stay in the quorum. Other late rotations keep the journal
                    // for recovery when that account signs in again.
                    try removeRotation(record)
                    if let stale = try store.load(), stale.matchesDevice(replacement),
                       !isBound(stale, to: sessionStore?.currentSnapshot()) { try store.clear() }
                    try await revokeLateReplacement(replacement)
                } else {
                    try saveRotation(record.transitioning(to: .outcomeUnknown))
                }
                throw CancellationError()
            }
            guard validReplacement(replacement, for: record, presenceOnly: presenceOnly) else {
                try quarantineUntrusted(replacement)
                if !isRetry { try removeRotation(record) }
                if isRetry { status = .pairAgain }
                throw invalidExchangeResponse()
            }
            let replaced = record.transitioning(to: .replaced, replacement: replacement)
            pendingExchangeWrites.append(.replacement(replaced))
            try persistPendingExchangeWrites()
            try promoteRotation(replaced, didInstall: didInstall)
        } else {
            // Fresh presence-only issuance always requires location consent (including fallback when renewal is unavailable).
            if presenceOnly && !canEnrollFresh { return false }
            try await issueFresh(session: session, actor: actor, deviceName: deviceName, isOwner: knownOwner,
                                 invalidPrior: nil, revision: revision, startingActive: active,
                                 presenceOptIn: canEnrollFresh,
                                 upgradesPresence: replacesForPresence, contractVersion: exchangeVersion,
                                 presenceOnly: presenceOnly, didInstall: didInstall)
        }
        return true
    }

    private func issueFresh(session: BoundSession, actor: String, deviceName: String, isOwner: Bool,
                            invalidPrior: StoredReceiptDeviceToken?, revision: Int,
                            startingActive: StoredReceiptDeviceToken?, presenceOptIn: Bool,
                            upgradesPresence: Bool = false, contractVersion: String? = nil,
                            presenceOnly: Bool = false,
                            didInstall: @MainActor (StoredReceiptDeviceToken) -> Void) async throws {
        let result: ExchangedDeviceToken
        rejectedRequestSession = nil
        do {
            result = try await api.exchange(session: session, deviceName: deviceName, priorToken: nil,
                                            presenceOptIn: presenceOptIn, contractVersion: contractVersion)
        } catch {
            guard isCurrentExchange(session, revision: revision), try store.load() == startingActive else {
                throw CancellationError()
            }
            // The old token still works: a full device list must not stop its rotations.
            if upgradesPresence, case .http(409, "device_token_limit_reached") = error as? DeviceExchangeError {
                throw DevicePairingError.deviceLimit
            }
            recordRequestRejection(error, session: session)
            try reportExchangeError(error, session: session, actor: actor, deviceName: deviceName,
                                    prior: invalidPrior, isOwner: isOwner)
            throw error
        }
        let replacement = storedExchange(result, server: session.origin)
        let old = invalidPrior ?? startingActive
        do {
            try await saveFresh(replacement, session: session, actor: actor, old: old,
                                revision: revision, startingActive: startingActive, upgradesPresence: upgradesPresence,
                                presenceOnly: presenceOnly)
        } catch {
            // Not installed, whatever failed, so it would never report: revoke it, or this device holds up the quorum.
            if Self.carriesPresence(replacement), validExchange(replacement, actor: actor) {
                try? await revokeLateReplacement(replacement)
            }
            throw error
        }
        didInstall(replacement)
        status = .paired
        pairingNotice = invalidPrior == nil ? nil : Self.newDeviceNotice
        showNewDeviceAlert = invalidPrior != nil
        try clearDeviceLimit(for: session)
        if let old, !old.matchesDevice(replacement), try !isReservedForRotation(old),
           invalidPrior != nil || isBound(old, to: session) {
            try store.addPendingRevocation(old, preservingExisting: true)
            try await revokeDetached(old)
        }
    }

    /// Saves a fresh token as the active one, or throws without having installed it.
    private func saveFresh(_ replacement: StoredReceiptDeviceToken, session: BoundSession, actor: String,
                           old: StoredReceiptDeviceToken?, revision: Int,
                           startingActive: StoredReceiptDeviceToken?, upgradesPresence: Bool,
                           presenceOnly: Bool = false) async throws {
        guard isCurrentExchange(session, revision: revision),
              try matchesActiveSlot(startingActive, retaining: replacement) else {
            try quarantineUntrusted(replacement)
            throw CancellationError()
        }
        guard validExchange(replacement, actor: actor, presenceOnly: presenceOnly) else {
            try quarantineUntrusted(replacement)
            throw invalidExchangeResponse()
        }
        if upgradesPresence, !Self.carriesPresence(replacement) {
            // The grant is gone meanwhile: nothing was gained, so the working token stays.
            try await revokeLateReplacement(replacement)
            throw CancellationError()
        }

        do {
            if let old, old.provenance == .legacyMigrated1x, old.actor == nil {
                // Keep the issuing bearer for exact-device recovery without associating it with this session.
                try quarantineUntrusted(old)
            }
            try store.save(replacement)
            pendingRetiredPrior = nil
        } catch {
            try quarantineUntrusted(replacement)
            throw DevicePairingError.storage
        }
    }

    /// Called when a session is signed out or replaced by another account. An exchange that completes
    /// for it afterwards revokes what hestia issued instead of leaving it live.
    func endSession(_ session: BoundSession?) {
        guard let session else { return }
        if let stored = try? store.load(), stored.retired == true, isBound(stored, to: session) {
            try? store.clear()
            pendingRetiredPrior = nil
        }
        guard !endedSessions.contains(session) else { return }
        endedSessions.append(session)
        if endedSessions.count > 8 { endedSessions.removeFirst() }
    }

    private func revokeLateReplacement(_ replacement: StoredReceiptDeviceToken) async throws {
        // A failed queue write must not stop the revoke itself, which queues the token again if it fails.
        try? store.addPendingRevocation(replacement, preservingExisting: true)
        try await revokeDetached(replacement)
    }

    private func matchesActiveSlot(_ expected: StoredReceiptDeviceToken?, retaining replacement: StoredReceiptDeviceToken) throws -> Bool {
        do {
            return try store.load() == expected
        } catch {
            try quarantineUntrusted(replacement)
            throw error
        }
    }

    private static func carriesPresence(_ token: StoredReceiptDeviceToken) -> Bool {
        token.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
    }

    private func isCurrentExchange(_ session: BoundSession, revision: Int) -> Bool {
        !Task.isCancelled && !pairingCancelled && sessionStore?.currentSnapshot() == session
            && supportsExchange(in: session) && revision == exchangeAuthorizationRevision
    }

    private func canUseOwnReceipts(_ capabilities: Capabilities) -> Bool {
        capabilities.ownBudget?.canUseReceipts == true
            && capabilities.ownBudget?.permissions.contains(.budgetReceiptsAdd) == true
    }

    /// True when this token's ledger can grant a scope the token does not carry.
    /// A rotation keeps `owner` and `ownerKey`, so another ledger's grants are
    /// not a reason to exchange again.
    private func needsSameLedgerScopeUpgrade(
        _ token: StoredReceiptDeviceToken, capabilities: Capabilities, budgetEligible: Bool, reviewEligible: Bool
    ) -> Bool {
        // Server rotation intersects with issued_permissions, so a presence-only token can never widen to budget/receipts.
        if Self.isPresenceOnlyToken(token) { return false }
        let issued = Set((token.issuedPermissions ?? []).compactMap(Permission.init(rawValue:)))
        let ledgerReceipts = receiptPermissions(for: token, capabilities: capabilities)
        if ledgerReceipts.contains(.budgetReceiptsAdd), !issued.contains(.budgetReceiptsAdd) { return true }
        // budget.view exists only on the actor's own ledger.
        if token.owner == token.actor, budgetEligible, !issued.contains(.budgetView) { return true }
        if reviewEligible, ReceiptReviewGate.requiredPermissions.isSubset(of: ledgerReceipts),
           !ReceiptReviewGate.requiredPermissions.isSubset(of: issued) { return true }
        return false
    }

    /// Device scopes hestia can put on this token's ledger.
    private func sameLedgerDeviceGrants(for token: StoredReceiptDeviceToken, capabilities: Capabilities) -> Set<Permission> {
        var grants = receiptPermissions(for: token, capabilities: capabilities)
            .intersection(Permission.deviceEligibleReceiptIDs)
        if token.owner == token.actor, let budget = capabilities.ownBudget,
           budget.canView, budget.permissions.contains(.budgetView) {
            grants.insert(.budgetView)
        }
        if token.owner != token.actor, let budget = capabilities.delegatedBudget {
            if budget.canView, budget.permissions.contains(.budgetView) { grants.insert(.budgetView) }
            if budget.canUseReceipts { grants.formUnion(budget.permissions.intersection(Permission.deviceEligibleReceiptIDs)) }
        }
        return grants
    }

    func matchesActiveCredential(_ denied: StoredReceiptDeviceToken) -> Bool {
        guard let active = try? store.load(), active.retired != true else { return false }
        return active.matchesBearer(denied) && active.ownerKey == denied.ownerKey
    }

    private func receiptPermissions(for token: StoredReceiptDeviceToken, capabilities: Capabilities) -> Set<Permission> {
        if token.owner != token.actor {
            guard let receipts = capabilities.delegatedReceipts, receipts.canUse else { return [] }
            return receipts.permissions
        }
        guard let budget = capabilities.ownBudget, budget.canUseReceipts else { return [] }
        return budget.permissions
    }

    private func supportsExchange(in session: BoundSession) -> Bool {
        authorizationSession == session && rollbackSession != session && publishedFeatures?.supports(.deviceExchange) == true
    }

    private func exchangeKnownUnavailable(at origin: URL) -> Bool {
        guard let session = authorizationSession, OriginMatcher.matches(session.origin, origin),
              let publishedFeatures else { return false }
        return rollbackSession == session || !publishedFeatures.supports(.deviceExchange)
    }

    private func storedExchange(_ result: ExchangedDeviceToken, server: URL) -> StoredReceiptDeviceToken {
        let ceiling = Set(result.issuedPermissions.compactMap(Permission.init(rawValue:)))
            .intersection(Permission.deviceEligibleIDs).map(\.rawValue).sorted()
        return .init(server: server, provenance: .exchanged, actor: result.actor, owner: result.owner,
                     ownerKey: result.ownerKey, issuedPermissions: result.issuedPermissions,
                     lastUsableCeiling: ceiling, deviceScope: result.scope, credential: result.credential)
    }

    private func ownerKeyMatches(_ replacement: StoredReceiptDeviceToken, priorOwnerKey: String?,
                                 priorOwner: String?, actor: String, presenceOnly: Bool) -> Bool {
        if let priorOwnerKey, replacement.ownerKey == priorOwnerKey { return true }
        // Under 0.133.0, hestia re-binds a former delegate's presence-only slot to the actor (#721).
        return presenceOnly
            && priorOwner != nil
            && priorOwner != actor
            && replacement.owner == actor
            && replacement.deviceScope == .receipts
            && replacement.issuedPermissions == [Permission.presenceReport.rawValue]
    }

    private func validExchange(_ token: StoredReceiptDeviceToken, actor: String, presenceOnly: Bool = false,
                               requireLivePresenceGrant: Bool = true) -> Bool {
        guard token.provenance == .exchanged && token.actor == actor && token.owner?.isEmpty == false
                && token.ownerKey?.isEmpty == false && !token.credential.tokenID.isEmpty
                && !token.credential.token.isEmpty else { return false }
        guard presenceOnly else { return true }
        let liveGrantOK = !requireLivePresenceGrant || publishedCapabilities?.installation.contains(.presenceReport) == true
        return token.owner == actor
            && token.deviceScope == .receipts
            && token.issuedPermissions == [Permission.presenceReport.rawValue]
            && liveGrantOK
    }

    private func validReplacement(_ token: StoredReceiptDeviceToken, for record: RotationJournalRecord,
                                  presenceOnly: Bool = false,
                                  requireLivePresenceGrant: Bool = true) -> Bool {
        guard validExchange(token, actor: record.capturedActor, presenceOnly: presenceOnly,
                            requireLivePresenceGrant: requireLivePresenceGrant),
              OriginMatcher.matches(token.server, record.server),
              token.credential.tokenID == record.slotTokenID else { return false }
        if let expectedOwnerKey = record.expectedOwnerKey {
            return ownerKeyMatches(token, priorOwnerKey: expectedOwnerKey,
                                   priorOwner: record.priorToken.owner, actor: record.capturedActor,
                                   presenceOnly: presenceOnly)
        }
        return token.actor == token.owner
    }

    private func invalidExchangeResponse() -> DevicePairingError {
        let error = APIError.unexpected("Invalid device exchange response")
        pairingNotice = error.title
        return .receipts(.api(error))
    }

    private func preserveRotation(after error: any Error, record: RotationJournalRecord, fromUnknown: Bool) throws {
        // A later rejection or transient failure cannot resolve an earlier ambiguous send.
        guard !fromUnknown else { return }
        if (error as? DeviceExchangeError)?.rejectedBeforeRotation == true {
            try removeRotation(record)
            return
        }
        // 404, 408 and 503 after send are transient, as are transport failures.
        try saveRotation(record.transitioning(to: .outcomeUnknown))
        status = .pairAgain
    }

    private func recordRequestRejection(_ error: any Error, session: BoundSession) {
        if (error as? DeviceExchangeError)?.isRequestRejection == true { rejectedRequestSession = session }
    }

    private func reportExchangeError(_ error: any Error, session: BoundSession, actor: String, deviceName: String,
                                     prior: StoredReceiptDeviceToken?, isOwner: Bool) throws {
        switch error as? DeviceExchangeError {
        case .http(401, _):
            requiresExchangeSignIn = true
            pairingNotice = APIError.unauthorized.title
        case .http(403, "budget_forbidden"):
            pairingNotice = APIError.forbidden.message
        case .http(409, "device_token_limit_reached"):
            let limit = DeviceExchangeLimit(server: session.origin, actor: actor, deviceName: deviceName,
                                            tokenID: prior?.credential.tokenID ?? deviceLimit?.tokenID, isOwner: isOwner)
            var limits = try store.loadDeviceExchangeLimits()
            limits.removeAll { $0.matches(session) }
            limits.append(limit)
            try store.saveDeviceExchangeLimits(limits)
            showDeviceLimit(limit)
            throw DevicePairingError.deviceLimit
        default:
            pairingNotice = APIError.wrap(error).title
        }
    }

    private func showDeviceLimit(_ limit: DeviceExchangeLimit) {
        deviceLimit = limit
        pairingNotice = limit.isOwner
            ? "hestia already has 5 paired devices. Remove one in hestia’s device list."
            : "hestia already has 5 paired devices. Ask the ledger owner to remove one."
    }

    private func restoreDeviceLimit(for session: BoundSession) throws {
        if let limit = try store.loadDeviceExchangeLimits().last(where: { $0.matches(session) }) {
            showDeviceLimit(limit)
        } else {
            deviceLimit = nil
        }
    }

    private func clearDeviceLimit(for session: BoundSession) throws {
        var limits = try store.loadDeviceExchangeLimits()
        let count = limits.count
        limits.removeAll { $0.matches(session) }
        if count != limits.count { try store.saveDeviceExchangeLimits(limits) }
        deviceLimit = nil
    }

    private func matchingRotation(for session: BoundSession, active: StoredReceiptDeviceToken?) throws -> RotationJournalRecord? {
        let quarantine = try store.loadRollbackQuarantine()
        return try store.loadRotationJournal().last { record in
            guard record.matchesSession(session), record.matchesPriorScope else { return false }
            if let active, active.matchesBearer(record.priorToken) || record.replacement.map(active.matchesBearer) == true {
                return true
            }
            if let active, active.retired != true, isBound(active, to: session) { return false }
            // After a switch, another actor can occupy the physical active slot.
            // A sent journal independently holds the previous actor's quarantined slot.
            return record.state != .intent || quarantine.contains(where: record.priorToken.matchesBearer)
        }
    }

    private func reconcileRotation(for session: BoundSession,
                                   didInstall: @MainActor (StoredReceiptDeviceToken) -> Void = { _ in }) throws {
        let active = try store.load()
        guard let record = try matchingRotation(for: session, active: active),
              !hasInFlightRevoke(for: record.priorToken) else { return }
        switch record.state {
        case .intent:
            try removeRotation(record)
        case .sent:
            try saveRotation(record.transitioning(to: .outcomeUnknown))
            status = .pairAgain
        case .outcomeUnknown:
            status = .pairAgain
        case .replaced:
            if let replacement = record.replacement, try isInRollbackQuarantine(replacement) {
                // This replacement was already quarantined after a rollback; remove the stale journal
                // without republishing it or dropping its quarantine entry so recovery rotates it.
                try removeSupersededRotations(after: record, replacement: replacement)
                status = .pairAgain
            } else {
                try promoteRotation(record) { replacement in
                    // Replaying cleanup for the already installed bearer does not install a new one.
                    if active?.matchesBearer(replacement) != true { didInstall(replacement) }
                }
            }
        }
    }

    private func protectsFromUse(_ token: StoredReceiptDeviceToken) throws -> Bool {
        try store.loadRotationJournal().contains {
            $0.state != .intent && $0.priorToken.matchesBearer(token) && $0.replacement?.matchesBearer(token) != true
        }
    }

    private func isReservedForRotation(_ token: StoredReceiptDeviceToken) throws -> Bool {
        if try store.loadRollbackQuarantine().contains(where: token.matchesDevice) { return true }
        return try store.loadRotationJournal().contains {
            token.matchesDevice($0.priorToken) || $0.replacement.map(token.matchesDevice) == true
        }
    }

    private func saveRotation(_ record: RotationJournalRecord) throws {
        var records = try store.loadRotationJournal()
        records.removeAll { $0.capturedActor == record.capturedActor && $0.priorToken.matchesBearer(record.priorToken) }
        records.append(record)
        try store.saveRotationJournal(records)
    }

    private func removeRotation(_ record: RotationJournalRecord) throws {
        var records = try store.loadRotationJournal()
        records.removeAll { $0.capturedActor == record.capturedActor && $0.priorToken.matchesBearer(record.priorToken) }
        try store.saveRotationJournal(records)
    }

    private func promoteRotation(_ record: RotationJournalRecord,
                                 didInstall: @MainActor (StoredReceiptDeviceToken) -> Void) throws {
        let isReboundPresenceOnly = record.replacement.map {
            Self.isPresenceOnlyToken($0)
                && record.priorToken.owner != record.capturedActor
                && Self.carriesPresence(record.priorToken)
        } == true
        guard let replacement = record.replacement,
              validReplacement(replacement, for: record, presenceOnly: isReboundPresenceOnly,
                               requireLivePresenceGrant: publishedCapabilities != nil) else {
            throw DevicePairingError.storage
        }
        try store.save(replacement)
        pendingRetiredPrior = nil
        didInstall(replacement)
        status = .paired
        pairingNotice = nil
        requiresExchangeSignIn = false
        if let session = sessionStore?.currentSnapshot() { try clearDeviceLimit(for: session) }
        try removeSupersededRotations(after: record, replacement: replacement)
    }

    private func removeSupersededRotations(after record: RotationJournalRecord, replacement: StoredReceiptDeviceToken) throws {
        let journal = try store.loadRotationJournal()
        let remaining = journal.filter { candidate in
            guard candidate.capturedActor == record.capturedActor, candidate.slotTokenID == record.slotTokenID,
                  OriginMatcher.matches(candidate.server, record.server) else { return true }
            if candidate.priorToken.matchesBearer(record.priorToken) { return false }
            guard candidate.state == .outcomeUnknown, candidate.matchesPriorScope else { return true }
            let sameLedger = candidate.expectedOwnerKey.map {
                ownerKeyMatches(replacement, priorOwnerKey: $0, priorOwner: candidate.priorToken.owner,
                                actor: candidate.capturedActor,
                                presenceOnly: Self.isPresenceOnlyToken(replacement)
                                    && Self.carriesPresence(candidate.priorToken))
            } ?? (replacement.actor == replacement.owner)
            return !sameLedger || candidate.priorToken.matchesBearer(replacement) ||
                candidate.replacement?.matchesBearer(replacement) == true
        }
        let replacementQuarantined = try isInRollbackQuarantine(replacement)
        let rollback = try store.loadRollbackQuarantine()
        let retained = rollback.filter { token in
            if replacementQuarantined, token.matchesBearer(replacement) { return true }
            guard token.actor == record.capturedActor, token.matchesDevice(replacement),
                  ownerKeyMatches(replacement, priorOwnerKey: token.ownerKey, priorOwner: token.owner,
                                  actor: record.capturedActor,
                                  presenceOnly: Self.isPresenceOnlyToken(replacement)
                                      && Self.carriesPresence(token)) else { return true }
            return remaining.contains { token.matchesBearer($0.priorToken) || $0.replacement.map(token.matchesBearer) == true }
        }
        pendingRollbackQuarantine.removeAll { token in
            if replacementQuarantined, token.matchesBearer(replacement) { return false }
            if token.matchesBearer(record.priorToken) { return true }
            guard token.actor == record.capturedActor, token.matchesDevice(replacement),
                  ownerKeyMatches(replacement, priorOwnerKey: token.ownerKey, priorOwner: token.owner,
                                  actor: record.capturedActor,
                                  presenceOnly: Self.isPresenceOnlyToken(replacement)
                                      && Self.carriesPresence(token)) else { return false }
            return !remaining.contains { token.matchesBearer($0.priorToken) || $0.replacement.map(token.matchesBearer) == true }
        }
        // Remove staged duplicates while rollback and journal protection still holds.
        try store.removePendingRevocation(record.priorToken)
        for token in rollback where !retained.contains(token) { try store.removePendingRevocation(token) }
        // Keep the replaced journal durable until recovery can safely replay all cleanup writes.
        if retained != rollback { try store.saveRollbackQuarantine(retained) }
        if remaining != journal { try store.saveRotationJournal(remaining) }
    }

    private func discardInvalidPrior(_ record: RotationJournalRecord) throws {
        try store.removePendingRevocation(record.priorToken)
        if let active = try store.load(), active.matchesBearer(record.priorToken) { try store.clear() }
        try removeRollbackToken(record.priorToken)
        try removeRotation(record)
        status = .pairAgain
    }

    private func isInRollbackQuarantine(_ token: StoredReceiptDeviceToken) throws -> Bool {
        if pendingRollbackQuarantine.contains(where: token.matchesBearer) { return true }
        return try store.loadRollbackQuarantine().contains(where: token.matchesBearer)
    }

    private func moveToRollbackQuarantine(_ token: StoredReceiptDeviceToken) throws {
        var tokens = try store.loadRollbackQuarantine()
        if !tokens.contains(where: token.matchesBearer) {
            tokens.append(token)
            try store.saveRollbackQuarantine(tokens)
        }
        if let active = try store.load(), active.matchesBearer(token) { try store.clear() }
        try store.removePendingRevocation(token)
        pendingRollbackQuarantine.removeAll(where: token.matchesBearer)
    }

    private func removeRollbackToken(_ token: StoredReceiptDeviceToken) throws {
        pendingRollbackQuarantine.removeAll(where: token.matchesBearer)
        var tokens = try store.loadRollbackQuarantine()
        let count = tokens.count
        tokens.removeAll(where: token.matchesBearer)
        if count != tokens.count { try store.saveRollbackQuarantine(tokens) }
    }

    private func quarantineUntrusted(_ token: StoredReceiptDeviceToken) throws {
        pendingExchangeWrites.append(.quarantine(token))
        try persistPendingExchangeWrites()
    }

    /// A returned bearer stays in memory until Keychain accepts its publication or quarantine.
    private func persistPendingExchangeWrites() throws {
        while let write = pendingExchangeWrites.first {
            switch write {
            case .replacement(let record):
                try saveRotation(record)
            case .quarantine(let token):
                var tokens = try store.loadUntrustedExchangeTokens()
                if !tokens.contains(where: token.matchesBearer) {
                    tokens.append(token)
                    try store.saveUntrustedExchangeTokens(tokens)
                }
            }
            pendingExchangeWrites.removeFirst()
        }
    }

    func handleTokenRejection(_ used: StoredReceiptDeviceToken, status: Int, code: String?) -> TokenRejection? {
        guard status == 401, !isRevoking, (try? store.load()) == used else { return nil }
        do {
            switch code {
            case "device_token_expired":
                guard try !protectsFromUse(used) else { return nil }
                if renewalRetryEnabled && used.provenance == .exchanged {
                    try store.save(used.withRetired(true))
                    pendingRetiredPrior = nil
                } else {
                    try store.clear()
                    if used.provenance == .exchanged { pendingRetiredPrior = used.withRetired(true) }
                }
                self.status = .pairAgain
                return .retired
            case "device_token_revoked":
                guard try !protectsFromUse(used) else { return nil }
                try store.clear()
                pendingRetiredPrior = nil
                self.status = .pairAgain
                return .retired
            case "device_token_invalid" where used.provenance == .exchanged:
                if let prior = used.renewalPrior, retriedRenewalPriors.insert(prior.credential.token).inserted {
                    try store.save(prior.asRetiredToken())
                    pendingRetiredPrior = nil
                    self.status = .pairAgain
                    return .retired
                }
                pendingRetiredPrior = nil
                rollbackSession = sessionStore?.currentSnapshot()
                exchangeAuthorizationRevision += 1
                do {
                    try moveToRollbackQuarantine(used)
                } catch {
                    if !pendingRollbackQuarantine.contains(where: used.matchesBearer) {
                        pendingRollbackQuarantine.append(used)
                    }
                    pairingNotice = DevicePairingError.storage.message
                }
                self.status = .pairAgain
                return .rollback
            default:
                return nil
            }
        } catch {
            self.status = .pairAgain
            pairingNotice = DevicePairingError.storage.message
            return nil
        }
    }
}
