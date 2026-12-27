import Foundation
import Observation

enum RefreshSource {
    case initialAuth, foreground, userPull, denial
}

enum DiscoveryOutcome: Equatable {
    case loaded, denied, unauthenticated, transientFailure, cancelledOrStale
}

/// Single source of truth for the app session: which backend, are we
/// authenticated, what's the latest snapshot, and the user prefs. Owns the API
/// client and the live event subscription.
@MainActor
@Observable
final class AppState {

    enum Phase: Equatable {
        case connecting
        case unconfigured            // first run: no backend saved yet — show onboarding, no error
        case needsAuth
        case ready
        case failed(APIError)
    }

    private(set) var phase: Phase = .connecting
    private var authorization: (features: ServerFeatures?, capabilities: Capabilities?) = (nil, nil)
    var serverFeatures: ServerFeatures? { authorization.features }
    var capabilities: Capabilities? { authorization.capabilities }
    private(set) var receiptAccessGeneration = 0
    private(set) var notice: APIError?
    var whoami: Components.Schemas.WhoAmI? {
        capabilities.map { .init(role: $0.legacyRole, user: $0.user) }
    }
    private(set) var rooms: [RoomGroup] = []
    private(set) var summary: Summary?
    /// Hestia's mode from the last discovery snapshot (e.g. "standalone").
    private(set) var homeMode: String?
    /// A user refresh (pull-to-refresh or the Home overview button) is in flight. It stays set until
    /// the latest one finishes, so a superseded refresh can't clear it early.
    private(set) var isRefreshing = false
    /// The user refresh's own permission check was superseded by a foreground or denial
    /// check, and the refresh is waiting for that newer check before loading discovery.
    private(set) var isRefreshFollowingNewerCheck = false
    var homeOverview: HomeOverview? {
        // Both capabilities and legacy whoami supply the current session's user.
        HomeOverview(summary: summary, mode: homeMode, accountLabel: capabilities?.user)
    }
    private(set) var globals: Globals?
    private(set) var klima: Components.Schemas.Klima?
    private(set) var klimaState: Components.Schemas.KlimaState?
    private(set) var backendURLString: String
    private(set) var sessionStorageError: APIError?

    var tempScale: TempScale {
        didSet { UserDefaults.standard.set(tempScale.rawValue, forKey: Self.tempScaleKey) }
    }
    /// nil = follow the system language.
    var appLanguage: String? {
        didSet { UserDefaults.standard.set(appLanguage, forKey: Self.languageKey) }
    }

    /// Node ids whose state changed in the last moment (for a brief highlight).
    private(set) var recentlyChanged: Set<String> = []

    private static let tempScaleKey = "vesta.tempScale"
    private static let languageKey = "vesta.language"

    private let api: any HestiaAPI
    private let redeemQRLogin: @Sendable (URL, String) async throws -> QRLoginResponse
    private let sessionStore: CredentialSessionStore
    /// Signed-out bearers Hestia has not revoked yet. Nil falls back to a single logout attempt.
    private let logoutQueue: LogoutRetryQueue?
    private var backendURLStore: BackendURLStore { sessionStore.backendURLStore }
    private var activeOrigin: URL {
        sessionStore.currentSnapshot()?.origin ?? backendURLStore.currentEffectiveURL()
    }
    let receiptPairing: ReceiptPairing
    /// Away-alarm presence from the device-only home geofence (hestia #436).
    let presence: PresenceReporter
    /// Away-alarm push registration (hestia #441).
    let alarmPush: AlarmPushRegistrar
    private let alarmAPI: (any AlarmAPI)?
    @ObservationIgnored private weak var activeAlarmStore: AlarmStore?
    @ObservationIgnored private var alarmDevices: AlarmDevicesStore?
    @ObservationIgnored private var alarmRefusal = AlarmReadRefusal()
    @ObservationIgnored private var alarmAckAll = AlarmAckAllState()
    @ObservationIgnored private var alarmControlGeneration = 0
    /// The check that one more alarm recheck follows. A newer check or another session outdates it.
    @ObservationIgnored private var queuedAlarmRecheck: RefreshSnapshot?
    /// `notice` says that the open alarm screen closed for lost access.
    @ObservationIgnored private var showsAlarmLoss = false
    /// A notification tap asked for the alarm screen; Home opens it once the session is ready.
    private struct AlarmTap { let registrationID: String? }
    private var pendingAlarmTap: AlarmTap?
    var pendingAlarmScreen: Bool { pendingAlarmTap != nil }
    /// The pairing sheets requested or on screen, each until it has finished dismissing.
    private var pairingSheets: [UUID: (accessGeneration: Int, isShown: Bool)] = [:]
    private let makeEvents: @Sendable (SSESessionSnapshot) -> AsyncStream<EventStream.Event>
    private let eventRetryDelay: @Sendable (Duration) async throws -> Void
    private(set) var eventTask: Task<Void, Never>?
    private var eventRunID: UUID?
    private var eventStage: EventStage?
    /// The contract the open stream was requested with; nil until a run opens one.
    private var openEventContract: (version: String?, run: UUID)?
    private var isInForeground = true
    private var isVerifyingAlarmAccess = false
    private var lifecycleGeneration = 0
    private var didBootstrap = false
    private var needsSessionRestore = true
    private var isRestoringSession = false
    private var retryMigrationCleanup = false
    private var rejectedLegacyBearer = false
    private var retryInvalidation = false
    private var authAttempt = 0
    /// Bumped on sign-out and backend change so a login still in flight
    /// can't pair against the new session.
    private var sessionGeneration = 0 {
        didSet {
            cancelPresenceWithdrawal()
            deviceDenialRetrySleep?.task.cancel()
            deviceDenialRetrySleep = nil
            authorization.features?.supportsAlarmMemberAccess = nil
            alarmDevices?.clear()
            alarmDevices = nil
            alarmRefusal = AlarmReadRefusal()
            alarmAckAll = AlarmAckAllState()
            alarmPush.sessionDidChange()
            pendingAlarmTap = nil
        }
    }
    private var capabilitiesGeneration = 0
    private var discoveryGeneration = 0
    private var refreshRevision = 0
    /// The check that hestia answered with a 403.
    private var refusedRefresh: RefreshSnapshot?
    /// Bumped when a user refresh starts or the session resets; only the latest refresh may clear `isRefreshing`.
    private var userRefreshToken = 0
    /// Discovery loads in start order, and the newest one whose snapshot was published: a load
    /// that started earlier never overwrites the snapshot of one that started later.
    private var discoveryLoadsStarted = 0
    private var publishedDiscoveryLoad = 0
    private var activeCapabilitiesRefresh: CapabilityRefresh?
    @ObservationIgnored private weak var openReceiptFlow: ReceiptFlow?
    /// A new login waits for cleanup and the current backend switch's connection.
    private var resetTask: Task<Void, Never>?
    /// Finishes a denial after the capability refresh, or returns if the session moved on.
    private(set) var deviceDenialFollowUp: Task<Void, Never>?
    private var deviceDenialRetrySleep: (id: UUID, task: Task<Void, any Error>)?
    private weak var activeBudgetStore: BudgetStore?
    private var budgetGeneration = 0
    /// Session, budget access, and device credential captured when the open store was bound.
    private var openBudgetFence: BudgetReadFence?
    private var handledBudgetDenialGeneration: Int?
    private(set) var budgetDenialHandlingCount = 0
    private weak var activeReceiptReviewStore: ReceiptReviewStore?
    private var receiptReviewGeneration = 0
    private var handledReceiptReviewDenialGeneration: Int?
    private weak var activeAgendaStore: AgendaStore?
    private var presenceUnenrollPending = false
    @ObservationIgnored private(set) var presenceWithdrawalTask: Task<Void, Never>?
    private let presenceWithdrawalAPI: (any PresenceWithdrawingAPI)?
    private let presenceWithdrawalSleep: @Sendable (Duration) async throws -> Void
    /// The session whose user turned reporting on, until its device token has been replaced for it.
    private var presencePairPending: BoundSession?
    /// The session a 401 or expiry ended. Presence keeps using its still-valid device token until the
    /// next sign-in or an explicit sign-out; neither the token nor the intent is touched.
    private var expiredPresenceSession: BoundSession?
    /// hestia ended the session, rather than the user: the sign-in screen says so.
    var sessionEnded: Bool { expiredPresenceSession != nil || rejectedLegacyBearer }

    private struct DiscoveryFence: Equatable {
        let session: Int
        let discovery: Int
    }

    private struct Fence: Equatable {
        let discovery: DiscoveryFence
        let capabilities: Int
    }

    /// Session generation, budget access, and the installed device credential.
    /// The bearer is part of the credential: a same-slot rotation keeps the token
    /// id and owner key, and still closes Budget. Feature flags stay out.
    private struct BudgetReadFence: Equatable {
        let sessionGeneration: Int
        let access: BudgetAccess
        let tokenID: String
        let ownerKey: String
        let bearer: String
    }

    private enum EventStage {
        case opening(Fence)
        case connected
        case backingOff
    }

    private struct RefreshSnapshot: Equatable {
        let origin: URL
        let session: Int
        let revision: Int
    }

    private enum SessionRestore {
        case ready
        case verifiedLegacy(ServerFeatures, Capabilities)
        case deferred
    }

    private struct CleanupSnapshot: Sendable {
        let oldSession: BoundSession?
        let detachedDevice: StoredReceiptDeviceToken?
    }

    private struct AuthAttempt {
        let id: Int
        let session: Int
    }

    private struct LoginCommit {
        let hydration: CapabilityRefresh?
        let cleanup: Task<Void, Never>?
    }

    private struct CapabilityRefresh {
        let source: RefreshSource
        let snapshot: RefreshSnapshot
        let task: Task<Fence?, Never>
    }

    private var currentDiscoveryFence: DiscoveryFence {
        DiscoveryFence(session: sessionGeneration, discovery: discoveryGeneration)
    }

    private var currentFence: Fence {
        Fence(discovery: currentDiscoveryFence, capabilities: capabilitiesGeneration)
    }

    private func isCurrent(_ fence: Fence) -> Bool {
        !Task.isCancelled && fence == currentFence
    }

    private var currentRefreshSnapshot: RefreshSnapshot {
        RefreshSnapshot(origin: activeOrigin, session: sessionGeneration, revision: refreshRevision)
    }

    private func isCurrent(_ snapshot: RefreshSnapshot, phase expectedPhase: Phase) -> Bool {
        !Task.isCancelled && snapshot == currentRefreshSnapshot && phase == expectedPhase
    }

    private func isCurrentDiscovery(_ fence: DiscoveryFence) -> Bool {
        !Task.isCancelled && fence == currentDiscoveryFence && canViewIOC
    }

    var allDevices: [IdentifiedDevice] { rooms.flatMap(\.devices) }
    var canScanQRLogin: Bool {
        phase == .unconfigured || (phase == .needsAuth && serverFeatures?.supports(.qrLogin) == true)
    }
    var savedBackendOverride: URL? {
        backendURLStore.loadOverrideRecord().flatMap { URL(string: $0.urlString) }
    }
    var canViewIOC: Bool { capabilities?.canViewIOC == true }
    var isReadOnly: Bool { capabilities?.canControlIOC != true }
    var receiptsAPI: (any ReceiptsAPI)? {
        guard capabilities?.canUseReceipts == true, let api = api as? any ReceiptsAPI else { return nil }
        return scopedReceiptsAPI(api, scope: currentReceiptScope)
    }

    var receiptsUseExchange: Bool { serverFeatures?.supports(.deviceExchange) == true }

    enum ReceiptPairingAction: Equatable {
        /// The server exchanges the signed-in session for a device token.
        case pair
        /// The exchange rejected the session, so the user has to sign in again first.
        case signIn
        /// The server doesn't offer `device_exchange`, so this iPhone can't pair with it.
        case updateServer
    }

    /// What the pairing UI offers. Pairing only uses the device exchange.
    var receiptPairingAction: ReceiptPairingAction {
        guard receiptsUseExchange else { return .updateServer }
        return receiptPairing.requiresExchangeSignIn ? .signIn : .pair
    }

    static let updateServerToPairNotice: LocalizedStringResource = "Update Hestia to pair this phone."

    /// What a confirmed **Unpair phone** removes: the credential stored when the user confirmed, in the
    /// receipt access generation of that moment.
    struct ReceiptUnpairTarget: Equatable {
        let accessGeneration: Int
        let token: StoredReceiptDeviceToken
    }

    /// Captures the unpair target synchronously at confirmation, or `nil` when no credential is stored.
    func receiptUnpairTarget() throws -> ReceiptUnpairTarget? {
        guard let token = try receiptPairing.currentActiveToken() else { return nil }
        return ReceiptUnpairTarget(accessGeneration: receiptAccessGeneration, token: token)
    }

    /// Unpairs `target` only while its generation is current and its credential is still the stored one,
    /// so an exchange or scope change between confirmation and this call never revokes a newer credential.
    func unpairReceipts(_ target: ReceiptUnpairTarget) async throws {
        guard target.accessGeneration == receiptAccessGeneration else { return }
        let active: StoredReceiptDeviceToken?
        do {
            active = try receiptPairing.currentActiveToken()
        } catch {
            throw DevicePairingError.storage
        }
        guard active == target.token else { return }
        let pending = presence.pendingWithdrawal
        let wasUnpaired = presence.isUnpaired
        let wasPaused = presence.isPaused
        // Stop before the revocation await. The opt-in and home stay, so pairing again enrolls this iPhone.
        guard presence.stop(clearingOptIn: false) else { throw DevicePairingError.storage }
        requestPresencePair(false)
        var didDetach = false
        defer {
            if !didDetach, !wasUnpaired {
                presence.restoreAfterFailedUnpair(wasPaused: wasPaused)
            } else {
                presence.settleUnpaired()
            }
        }
        // Unpair also ends alarm push: delete the registration with the session, then unregister from APNs.
        // Only once the credential is gone: an unpair that fails leaves the alerts on.
        let pushTarget = alarmTarget(forPush: true)
        try await receiptPairing.unpair(expected: target.token) {
            didDetach = true
            if let pending { endPresenceWithdrawal(pending) }
            alarmPush.stop(target: pushTarget)
        }
    }

    private var currentReceiptScope: ReceiptSessionScope {
        let session = sessionStore.currentSnapshot()
        let origin = session?.origin ?? activeOrigin
        let token = receiptPairing.credential(for: origin, session: session)
        return .init(origin: origin, actor: session?.actor, ownerKey: token?.ownerKey, credential: token?.credential)
    }

    private func receiptScopeValidator(requiresAccess: Bool) -> @MainActor @Sendable (ReceiptSessionScope) -> Bool {
        let session = sessionGeneration
        let access = receiptAccessGeneration
        return { [weak self] scope in
            guard let self, session == sessionGeneration, scope == currentReceiptScope,
                  capabilities?.canUseReceipts == true else { return false }
            return !requiresAccess || hasReceiptAccess(session: session, generation: access)
        }
    }

    private func scopedReceiptsAPI(_ api: any ReceiptsAPI, scope: ReceiptSessionScope) -> any ReceiptsAPI {
        DenialReportingReceiptsAPI(api: api, scope: scope,
                                   isScopeCurrent: receiptScopeValidator(requiresAccess: true),
                                   isCleanupScopeCurrent: receiptScopeValidator(requiresAccess: false)) { [weak self] error, scope in
            self?.handleReceiptFailure(error, scope: scope)
        }
    }

    private func hasReceiptAccess(session: Int, generation: Int) -> Bool {
        sessionGeneration == session && receiptAccessGeneration == generation && capabilities?.canUseReceipts == true
    }


    /// Native budget reads stay hidden until hestia advertises
    /// `budget_native_read` and capabilities grant `budget.view` (V2 plan §10).
    /// The build flag is on in every configuration. Tests can still turn it off.
    var nativeBudgetEnabled = AppConfig.nativeBudgetEnabledForBuild {
        didSet {
            if nativeBudgetEnabled != oldValue { closeBudget() }
        }
    }
    var budgetAccess: BudgetAccess? {
        BudgetAccess.resolve(enabled: nativeBudgetEnabled, features: serverFeatures, capabilities: capabilities)
    }

    var budgetAPI: (any BudgetAPI)? {
        guard let api = api as? any BudgetAPI, let session = sessionStore.currentSnapshot(),
              let access = budgetAccess,
              let token = receiptPairing.nativeBudgetCredential(for: session.origin, session: session) else { return nil }
        let generation = budgetGeneration
        let capturedSession = sessionGeneration
        let scope = ReceiptSessionScope(
            origin: session.origin, actor: session.actor, ownerKey: token.ownerKey, credential: token.credential
        )
        return SessionBoundBudgetAPI(api: api, scope: scope, isCurrent: { [weak self] in
            self?.isCurrentBudgetAPI(
                session: session, token: token, generation: generation,
                sessionGeneration: capturedSession, expectedAccess: access
            ) == true
        }, onDenial: { [weak self] error in
            guard let self, handledBudgetDenialGeneration != generation,
                  isCurrentBudgetAPI(
                    session: session, token: token, generation: generation,
                    sessionGeneration: capturedSession, expectedAccess: access
                  ) else { return false }
            handledBudgetDenialGeneration = generation
            budgetDenialHandlingCount += 1
            closeBudget()
            switch error {
            case .forbidden: handleDeviceFailure(.forbidden, used: token)
            case .expiredDeviceToken: handleDeviceFailure(.expiredDeviceToken, used: token)
            case .revokedDeviceToken: handleDeviceFailure(.revokedDeviceToken, used: token)
            case .invalidDeviceToken: handleDeviceFailure(.invalidDeviceToken, used: token)
            case .unauthorized: _ = beginCapabilityRefresh(source: .denial)
            default: break
            }
            return true
        })
    }

    /// Shown where Budget would be when a delegated grant exists but the installed
    /// token does not carry `budget.view`. Nothing is exchanged until the user pairs.
    var budgetPairingNotice: LocalizedStringResource? {
        guard phase == .ready, budgetAccess?.role == .delegate, budgetAPI == nil else { return nil }
        if hasBoundDeviceForSettings {
            return "To see the shared budget, unpair this device and pair it again in Settings."
        }
        return "To see the shared budget, pair this device in Settings."
    }

    /// Pair, unpair, and the five-device notice. For a presence-only phone without a token yet, pairing appears
    /// only once consent (Always + home) is ready so the button never does nothing; a bound phone keeps Unpair.
    var showsDevicePairingSettings: Bool {
        receiptsAPI != nil || budgetAccess != nil
            || (showsPresenceSettings && (hasBoundDeviceForSettings || (presence.isEnabled && presence.isMonitoringReady)))
    }

    var pairingSectionTitle: LocalizedStringResource {
        if receiptsAPI != nil { return "Receipts" }
        if budgetAccess != nil { return "Budget" }
        return "Away alarm"
    }

    /// Home opens the receipt scanner only when the bound token can add receipts.
    var canCaptureReceipt: Bool {
        receiptsAPI != nil && receiptPairing.status == .paired
    }

    /// Settings lists Unpair for any bound device token, including a budget-only or presence-only one.
    var hasBoundDeviceForSettings: Bool {
        receiptPairing.hasBoundDeviceSlot
    }

    /// A rotation keeps this token's permission ceiling, so it cannot add `budget.view`, receipts, or `presence.report`.
    var offersRotatingDevicePair: Bool {
        guard receiptPairingAction == .pair, hasBoundDeviceForSettings else { return false }
        if budgetAccess?.role == .delegate, budgetAPI == nil { return false }
        if (capabilities?.canUseReceipts == true || budgetAccess != nil),
           receiptPairing.hasStoredPresenceOnlyToken(for: sessionStore.currentSnapshot()) { return false }
        // A rotation keeps the token's ceiling, so it cannot add presence.report either.
        if presenceOptInNotice != nil { return false }
        return true
    }

    // MARK: - Away alarm presence

    /// True for a signed-in account with `presence.report` and neither receipts nor any budget (own or delegated).
    private func isPresenceOnlyAccount(capabilities: Capabilities?, features: ServerFeatures?) -> Bool {
        guard let capabilities, !capabilities.isAuthOff,
              capabilities.installation.contains(.presenceReport),
              !capabilities.canUseReceipts,
              !NativeBudgetGate.isEligible(enabled: nativeBudgetEnabled, features: features, capabilities: capabilities)
        else { return false }
        let hasOwnBudget = capabilities.ownBudget?.canView == true
            && capabilities.ownBudget?.permissions.contains(.budgetView) == true
        let hasDelegatedBudget = capabilities.delegatedBudget?.canView == true
            && capabilities.delegatedBudget?.permissions.contains(.budgetView) == true
        return !hasOwnBudget && !hasDelegatedBudget
    }

    /// Settings shows **Away alarm** only for a signed-in actor whose capabilities grant
    /// `presence.report` on a hestia that can exchange a device token for it.
    var showsPresenceSettings: Bool {
        guard phase == .ready, let capabilities, !capabilities.isAuthOff,
              capabilities.installation.contains(.presenceReport),
              serverFeatures?.supports(.deviceExchange) == true,
              sessionStore.currentSnapshot()?.actor?.isEmpty == false else { return false }
        if isPresenceOnlyAccount(capabilities: capabilities, features: serverFeatures) {
            return serverFeatures?.supportsPresenceOnlyDeviceExchange == true
        }
        return true
    }

    /// A manager removed this iPhone remotely (403); persisted across relaunches until enrolled again.
    private var isPresenceRemoved: Bool {
        presence.isRemoved && presence.isEnabled(for: presenceBinding)
    }

    /// Like the shared-budget notice: an opted-in iPhone whose token lacks presence.report must pair afresh.
    var presenceOptInNotice: LocalizedStringResource? {
        guard showsPresenceSettings, presence.isEnabled else { return nil }
        let session = sessionStore.currentSnapshot()
        if hasBoundDeviceForSettings {
            guard presence.reportingRefused || isPresenceWithdrawn || isPresenceRemoved
                    || presence.reenrollAfterWithdrawal != nil
                    || (presence.isMonitoringReady && receiptPairing.boundTokenLacksPresence(for: session)) else { return nil }
            return "Unpair this phone and pair it again so it can report presence."
        }
        return "Pair this phone so it can report presence."
    }

    /// The **Report when I’m away** toggle.
    func setPresenceEnabled(_ enabled: Bool) {
        let binding = presenceBinding
        guard enabled else {
            let presenceOnly = isPresenceOnlyAccount(capabilities: capabilities, features: serverFeatures)
            let hasJournalPrior = binding.flatMap { try? receiptPairing.withdrawalRotationPrior(for: $0) } != nil
            let hasEndedPO = sessionStore.currentSnapshot().flatMap {
                receiptPairing.endedPresenceOnlyToken(for: $0)
            } != nil
            if presenceOnly, !hasJournalPrior,
               serverFeatures?.supportsPresenceOnlyDeviceExchange == true || hasEndedPO {
                // Opting out revokes a live presence-only token directly. For an ended token on a server that may
                // hold an unused renewal successor, mark it for the single 0.133.0 opt-out drop instead of renewing.
                let pending = presence.pendingWithdrawal
                presence.setEnabled(false)
                if let pending { endPresenceWithdrawal(pending) }
                if let session = sessionStore.currentSnapshot() {
                    if serverFeatures?.supportsPresenceOnlyDeviceExchange == false
                        || (serverFeatures?.supportsPresenceOnlyDeviceExchange == true
                            && serverFeatures?.presenceOnlyRenewalRetry == false) {
                        receiptPairing.clearEndedPresenceOnlyToken(for: session)
                    } else {
                        receiptPairing.markEndedPresenceOnlyOptOut(for: session)
                    }
                }
                requestPresencePair(false)
                presenceUnenrollPending = true
                unenrollPresenceIfNeeded()
                return
            }
            if presence.pendingWithdrawal != nil {
                withdrawPresenceIfNeeded()
                return
            }
            let savedWithdrawal: Bool
            if let binding, presenceWithdrawalAPI != nil, receiptsUseExchange,
               (receiptPairing.isBusy && receiptPairing.mayReportPresence) || (try? receiptPairing.currentActiveToken()).map({
                   isWithdrawalCredential($0, for: binding)
                       && $0.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true
               }) == true {
                savedWithdrawal = presence.beginWithdrawal(for: binding)
            } else {
                presence.setEnabled(false)
                savedWithdrawal = false
            }
            requestPresencePair(false)
            presenceUnenrollPending = !savedWithdrawal
            if savedWithdrawal {
                withdrawPresenceIfNeeded()
            } else {
                unenrollPresenceIfNeeded()
            }
            return
        }
        // A manager removed this iPhone: joining again takes an explicit Unpair and Pair.
        let wasRemoved = isPresenceWithdrawn
        presence.bind(binding)
        presence.setEnabled(true, for: binding)
        if presence.isEnabled { cancelPresenceWithdrawal() }
        requestPresencePair(!wasRemoved)
        pairForPresenceIfNeeded()
    }

    /// **Set home here**, which also enrolls this iPhone once reporting can work.
    func setPresenceHome() async {
        let wasRemoved = isPresenceWithdrawn
        guard await presence.setHomeHere(), presence.isEnabled, !wasRemoved else { return }
        requestPresencePair(true)
        pairForPresenceIfNeeded()
    }

    /// Only the user's own action asks to enroll, never a launch or a refusal: a phone whose reporting
    /// hestia gave to another one must not take it back by itself.
    private func requestPresencePair(_ requested: Bool) {
        presencePairPending = requested ? sessionStore.currentSnapshot() : nil
        presence.setEnrollmentPending(presencePairPending != nil)
    }

    /// The account the persisted intent and home point belong to.
    private var presenceBinding: PresenceBinding? {
        PresenceBinding(session: sessionStore.currentSnapshot())
    }

    /// Binds the opt-in to the account whose session is in place. After a session change that never committed,
    /// its device token is first taken off the revocation list; until that succeeds nothing reports without a session.
    private func resumePresence(_ binding: PresenceBinding?) {
        guard let binding else { return }
        if presence.isSuspended(for: binding),
           (try? receiptPairing.keepPresenceCredential(for: binding)) == nil { return }
        presence.bind(binding)
        presence.settleUnpaired()
        // A request waiting for Always or the home point outlives a relaunch.
        if presence.isEnabled, presence.isEnrollmentPending || presence.reenrollAfterWithdrawal != nil,
           !isPresenceWithdrawn {
            presencePairPending = sessionStore.currentSnapshot()
        }
    }

    /// With the intent off, a token still carrying presence.report rotates once without the opt-in
    /// (or revokes directly when it is a presence-only account's token).
    /// An ended presence-only token marked `optOutPending` runs the single 0.133.0 drop request instead of renewing.
    /// A busy exchange defers this until it settles; a failed attempt retries on foreground.
    private func unenrollPresenceIfNeeded() {
        guard phase == .ready, presenceUnenrollPending, !presence.isEnabled, !receiptPairing.isBusy else { return }
        presenceUnenrollPending = false
        guard let session = sessionStore.currentSnapshot() else { return }
        let presenceOnly = isPresenceOnlyAccount(capabilities: capabilities, features: serverFeatures)
        if presenceOnly {
            if receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) == nil,
               receiptPairing.endedPresenceOnlyToken(for: session) != nil {
                if serverFeatures?.supportsPresenceOnlyDeviceExchange == false
                    || (serverFeatures?.supportsPresenceOnlyDeviceExchange == true
                        && serverFeatures?.presenceOnlyRenewalRetry == false) {
                    receiptPairing.clearEndedPresenceOnlyToken(for: session)
                } else {
                    receiptPairing.markEndedPresenceOnlyOptOut(for: session)
                }
            }
            if receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) != nil {
                let generation = sessionGeneration
                Task { [weak self] in
                    guard let self, generation == sessionGeneration, session == sessionStore.currentSnapshot(),
                          !presence.isEnabled else { return }
                    await dropEndedPresenceOnlyOptOutIfNeeded()
                }
                return
            }
        }
        guard let token = try? receiptPairing.currentActiveToken(),
              token.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true else { return }
        let revokeDirectly = presenceOnly && token.actor == session.actor
        let generation = sessionGeneration
        Task { [weak self] in
            guard let self, generation == sessionGeneration, session == sessionStore.currentSnapshot(),
                  !presence.isEnabled, presence.pendingWithdrawal == nil else { return }
            if revokeDirectly {
                try? await receiptPairing.unpair(expected: token)
            } else {
                try? await exchangeDeviceToken(reason: .refresh)
            }
        }
    }

    private func dropEndedPresenceOnlyOptOutIfNeeded(startPendingPair: Bool = true) async {
        guard phase == .ready, let session = sessionStore.currentSnapshot(),
              let prior = receiptPairing.pendingEndedPresenceOnlyOptOut(for: session),
              !receiptPairing.isBusy else { return }
        let generation = sessionGeneration
        let lifecycle = lifecycleGeneration
        let authRevision = receiptPairing.authorizationRevision
        guard let support = await api.probePresenceOnlyDeviceExchange(on: session.origin) else { return }
        guard generation == sessionGeneration, session == sessionStore.currentSnapshot(),
              !Task.isCancelled, lifecycle == lifecycleGeneration,
              authRevision == receiptPairing.authorizationRevision,
              receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) == prior else { return }
        guard support.supported, support.renewalRetry else {
            receiptPairing.clearEndedPresenceOnlyToken(for: session)
            if startPendingPair { pairForPresenceIfNeeded() }
            return
        }
        guard let deviceName = try? ReceiptPairing.deviceName else { return }
        await receiptPairing.dropEndedPresenceOnlySuccessor(session: session, prior: prior, deviceName: deviceName)
        if startPendingPair, !Task.isCancelled, generation == sessionGeneration,
           session == sessionStore.currentSnapshot(),
           receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) == nil {
            pairForPresenceIfNeeded()
        }
    }

    private func isWithdrawalCredential(_ token: StoredReceiptDeviceToken, for binding: PresenceBinding) -> Bool {
        token.provenance == .exchanged && token.credential.token.hasPrefix("hdt1.")
            && token.actor == binding.actor && OriginMatcher.matches(token.server, binding.origin)
    }

    private func cancelPresenceWithdrawal() {
        presenceWithdrawalTask?.cancel()
        presenceWithdrawalTask = nil
    }

    private func endPresenceWithdrawal(_ pending: PendingPresenceWithdrawal) {
        if presence.pendingWithdrawal?.id == pending.id, presence.updateWithdrawal(nil) {
            cancelPresenceWithdrawal()
        }
    }

    private func withdrawPresenceIfNeeded() {
        guard serverFeatures != nil, presenceWithdrawalTask == nil, !receiptPairing.isBusy, let api = presenceWithdrawalAPI,
              let pending = presence.pendingWithdrawal else { return }
        let session = sessionGeneration
        guard isCurrentWithdrawal(pending, session: session) else { return }
        presenceWithdrawalTask = Task { [weak self, presenceWithdrawalSleep] in
            defer {
                if let self, !Task.isCancelled {
                    presenceWithdrawalTask = nil
                    unenrollPresenceIfNeeded()
                }
            }
            do {
                if let delay = PresenceWithdrawalContract.retryDelay(pending.retryAfter?.timeIntervalSinceNow) {
                    try await presenceWithdrawalSleep(.seconds(delay))
                }
                var attempt = 1
                while let delay = await self?.withdrawOnce(pending, session: session, api: api, attempt: attempt) {
                    try await presenceWithdrawalSleep(.seconds(delay))
                    attempt = min(attempt + 1, PresenceReporter.maxRetryAttempts)
                }
            } catch { }
        }
    }

    private func isCurrentWithdrawal(_ pending: PendingPresenceWithdrawal, session: Int) -> Bool {
        !Task.isCancelled && sessionGeneration == session && !presence.isEnabled
            && presence.pendingWithdrawal?.id == pending.id
            && OriginMatcher.matches(activeOrigin, pending.binding.origin)
            && (presenceBinding == nil || presenceBinding == pending.binding)
    }

    private func withdrawOnce(_ pending: PendingPresenceWithdrawal, session: Int,
                              api: any PresenceWithdrawingAPI, attempt: Int) async -> TimeInterval? {
        guard isCurrentWithdrawal(pending, session: session) else { return nil }
        let backoff = PresenceReporter.backoff(attempt)
        guard !receiptPairing.isBusy else { return backoff }
        do {
            guard receiptsUseExchange else { return fallBackFromWithdrawal() ? nil : backoff }
            if let prior = try receiptPairing.withdrawalRotationPrior(for: pending.binding) {
                if isPresenceOnlyAccount(capabilities: capabilities, features: serverFeatures),
                   serverFeatures?.supportsPresenceOnlyDeviceExchange == true {
                    try await receiptPairing.revokeUnrotatablePresenceWithdrawal(for: pending.binding, prior: prior)
                } else {
                    do {
                        try await exchangeDeviceToken(reason: .refresh, refreshOnDenial: false)
                    } catch DevicePairingError.receipts(.forbidden) {
                        guard isCurrentWithdrawal(pending, session: session) else { return nil }
                        // A denial can be the first indication that this ledger's remaining grants were removed.
                        if prior.issuedPermissions != [Permission.presenceReport.rawValue] {
                            guard let refresh = beginCapabilityRefresh(source: .denial) else { return backoff }
                            let fence = await refresh.task.value
                            guard isCurrentWithdrawal(pending, session: session) else { return nil }
                            guard receiptsUseExchange else { return fallBackFromWithdrawal() ? nil : backoff }
                            guard let fence, isCurrent(fence), matchesRefresh(refresh.snapshot) else { return backoff }
                        }
                        try await receiptPairing.revokeUnrotatablePresenceWithdrawal(for: pending.binding, prior: prior)
                    } catch { }
                }
                guard isCurrentWithdrawal(pending, session: session) else { return nil }
                guard receiptsUseExchange else { return fallBackFromWithdrawal() ? nil : backoff }
                guard !receiptPairing.isBusy, try receiptPairing.withdrawalRotationPrior(for: pending.binding) == nil
                else { return backoff }
            }
            guard let token = try receiptPairing.currentActiveToken() else {
                return presence.updateWithdrawal(nil) ? nil : backoff
            }
            if token.issuedPermissions?.contains(Permission.presenceReport.rawValue) == false {
                return presence.updateWithdrawal(nil) ? nil : backoff
            }
            guard isWithdrawalCredential(token, for: pending.binding) else {
                return fallBackFromWithdrawal() ? nil : backoff
            }
            let target = PresenceReportTarget(origin: pending.binding.origin, credential: token.credential)
            let result: Result<PresenceWithdrawalResult, PresenceWithdrawalFailure>
            do { result = .success(try await api.withdrawPresence(from: target)) }
            catch { result = .failure((error as? PresenceWithdrawalFailure) ?? .retryable(delay: nil)) }
            guard isCurrentWithdrawal(pending, session: session) else { return nil }
            guard receiptsUseExchange else { return fallBackFromWithdrawal() ? nil : backoff }
            if case .failure(.retryable(let delay)) = result {
                guard let delay = PresenceWithdrawalContract.retryDelay(delay) else { return backoff }
                let wait = max(backoff, delay)
                var delayed = pending
                delayed.retryAfter = Date(timeIntervalSinceNow: wait)
                presence.updateWithdrawal(delayed)
                return wait
            }
            guard !receiptPairing.isBusy, try receiptPairing.currentActiveToken() == token,
                  try receiptPairing.withdrawalRotationPrior(for: pending.binding) == nil else { return backoff }
            switch result {
            case .success(let response):
                let remaining = response.tokenRevoked ? nil : response.issuedPermissions
                return completePresenceWithdrawal(token, remaining: remaining) ? nil : backoff
            case .failure(.revoked):
                return completePresenceWithdrawal(token, remaining: nil) ? nil : backoff
            case .failure(.unavailable) where token.issuedPermissions == [Permission.presenceReport.rawValue]:
                try await receiptPairing.unpair(expected: token)
                guard isCurrentWithdrawal(pending, session: session) else { return nil }
                return presence.updateWithdrawal(nil) ? nil : backoff
            case .failure(.unavailable), .failure(.expired), .failure(.invalid):
                return fallBackFromWithdrawal() ? nil : backoff
            default:
                return backoff
            }
        } catch {
            return isCurrentWithdrawal(pending, session: session) ? backoff : nil
        }
    }

    private func fallBackFromWithdrawal() -> Bool {
        guard presence.updateWithdrawal(nil) else { return false }
        presenceUnenrollPending = true
        return true
    }

    private func completePresenceWithdrawal(_ token: StoredReceiptDeviceToken, remaining: [String]?) -> Bool {
        let scope = currentReceiptScope
        let reviewToken = currentReceiptReviewCredential
        guard (try? receiptPairing.applyPresenceWithdrawal(token, remaining: remaining)) == true else { return false }
        if scope != currentReceiptScope { receiptAccessGeneration += 1 }
        syncOpenBudgetBinding()
        if reviewToken != currentReceiptReviewCredential || receiptReviewAPI == nil { closeReceiptReview() }
        else { activeReceiptReviewStore?.updateMatchAccess() }
        return presence.updateWithdrawal(nil)
    }

    /// Replaces a device token issued without presence.report, or pairs a presence-only phone after opt-in.
    /// If that fails, the old token stays and `presenceOptInNotice` says what to do.
    /// Waits for an exchange or a rotation already in flight.
    private func pairForPresenceIfNeeded() {
        if presence.reenrollAfterWithdrawal == nil, !receiptPairing.isBusy,
           let token = try? receiptPairing.currentActiveToken(),
           token.issuedPermissions?.contains(Permission.presenceReport.rawValue) == true { requestPresencePair(false) }
        let needsFreshPresenceOnlyPair = isPresenceOnlyAccount(capabilities: capabilities, features: serverFeatures)
            && !hasBoundDeviceForSettings && !isPresenceRemoved
        let canPairForPresence = showsPresenceSettings
            || (presence.reenrollAfterWithdrawal != nil
                && phase == .ready
                && capabilities?.isAuthOff == false
                && capabilities?.installation.contains(.presenceReport) == true
                && serverFeatures?.supports(.deviceExchange) == true
                && sessionStore.currentSnapshot()?.actor?.isEmpty == false)
        guard let session = presencePairPending, session == sessionStore.currentSnapshot(), presence.isMonitoringReady,
              !isPresenceWithdrawn, canPairForPresence, !receiptPairing.isBusy,
              presence.reenrollAfterWithdrawal != nil
                || receiptPairing.boundTokenLacksPresence(for: session)
                || needsFreshPresenceOnlyPair else { return }
        let generation = sessionGeneration
        if receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) != nil {
            // Keep presencePairPending armed so dropEndedPresenceOnlyOptOutIfNeeded starts the fresh pair only after
            // hestia has dropped any unused renewal successor.
            Task { [weak self] in
                guard let self, generation == sessionGeneration, session == sessionStore.currentSnapshot() else { return }
                await dropEndedPresenceOnlyOptOutIfNeeded()
            }
            return
        }
        Task { [weak self] in
            // Another exchange that got in first keeps the request; it runs when that one settles.
            guard let self, generation == sessionGeneration, session == sessionStore.currentSnapshot(),
                  session == presencePairPending, presence.isMonitoringReady, !receiptPairing.isBusy else { return }
            // One attempt per request: a refusal shows its notice and waits for the user.
            requestPresencePair(false)
            try? await exchangeDeviceToken(reason: .presence)
        }
    }

    private var presenceAllowedByCapabilities: Bool {
        if serverFeatures?.supports(.deviceExchange) == false { return false }
        guard let capabilities else { return true }
        return !capabilities.isAuthOff && capabilities.installation.contains(.presenceReport)
    }

    private func presenceTarget() -> PresenceReportTarget? {
        guard presence.reenrollAfterWithdrawal == nil else { return nil }
        if let session = sessionStore.currentSnapshot() {
            guard let token = receiptPairing.presenceCredential(for: session) else { return nil }
            return presenceTarget(token, origin: session.origin)
        }
        if let expired = expiredPresenceSession {
            guard let token = receiptPairing.presenceCredential(for: expired, afterSessionExpiry: true) else { return nil }
            return presenceTarget(token, origin: expired.origin)
        }
        // No session: a cold region wake on a locked iPhone cannot read it yet (it is readable only while
        // unlocked), or it expired in an earlier launch. The device-only binding names the account the opt-in
        // belongs to (a sign-out removes it first), and only a device token issued presence.report for exactly
        // that origin and actor may report. The session bearer itself is never needed here.
        guard let binding = presence.binding else { return nil }
        let bound = BoundSession(origin: binding.origin, actor: binding.actor, token: "")
        guard let token = receiptPairing.presenceCredential(for: bound, afterSessionExpiry: true) else { return nil }
        return presenceTarget(token, origin: binding.origin)
    }

    /// Nil for an enrollment a manager removed: hestia would refuse the report.
    private func presenceTarget(_ token: StoredReceiptDeviceToken, origin: URL) -> PresenceReportTarget? {
        guard let actor = token.actor,
              !presence.isWithdrawn(token.credential.tokenID, for: PresenceBinding(origin: origin, actor: actor)) else { return nil }
        return PresenceReportTarget(origin: origin, credential: token.credential)
    }

    // MARK: - Away alarm screen and push

    /// The alarm screen and push settings share the server's alarm access rule for the signed-in actor.
    var canViewAlarm: Bool {
        alarmAPI != nil && hasAlarmAccess
    }

    /// `alarm.control`: without it the mode and acknowledgements are read-only.
    var canControlAlarm: Bool {
        canViewAlarm && capabilities?.canControlAlarm(on: serverFeatures) == true
    }

    private var supportsAlarmMemberContract: Bool { serverFeatures?.supportsAlarmMemberAccess == true }

    /// The presence devices: `alarm.control` and `system.manage_users`.
    private var canManageAlarm: Bool {
        canViewAlarm && capabilities?.canManageAlarm(on: serverFeatures) == true
    }

    /// **Alarm notifications** in Settings.
    var showsAlarmPushSettings: Bool { phase == .ready && hasAlarmAccess }

    /// Settings shows the **Away alarm** section for either presence reporting or alarm notifications.
    var showsAwayAlarmSettings: Bool { showsPresenceSettings || showsAlarmPushSettings }

    /// hestia's own permission list for the signed-in actor lacks the grant. Capabilities derived from a role are no such
    /// list and prove nothing, and neither do anonymous ones during same-origin re-authentication or when auth is off.
    private func hasLostGrant(_ permission: Permission) -> Bool {
        guard let capabilities, !capabilities.isAuthOff,
              serverFeatures?.supports(.capabilities) == true,
              sessionStore.currentSnapshot()?.actor?.isEmpty == false else { return false }
        return !capabilities.installation.contains(permission)
    }

    private var isAlarmGrantGone: Bool { hasLostGrant(.alarmView) }

    private var hasAlarmAccess: Bool {
        capabilities?.canViewAlarm(on: serverFeatures) == true
            && sessionStore.currentSnapshot()?.actor?.isEmpty == false
    }

    private func alarmTarget(forPush: Bool = false) -> AlarmSessionTarget? {
        guard let session = sessionStore.currentSnapshot(), session.actor?.isEmpty == false,
              !session.token.isEmpty else { return nil }
        return AlarmSessionTarget(origin: session.origin, token: session.token, sessionID: forPush ? session.commitID : nil)
    }

    /// The **Alarm notifications** toggle.
    func setAlarmPushEnabled(_ enabled: Bool) async {
        if enabled { alarmPush.bind(account: presenceBinding?.accountDigest) }
        await alarmPush.setEnabled(enabled)
    }

    /// Opens the alarm screen bound to the current session when access is granted.
    func makeAlarmStore(
        pollSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> AlarmStore? {
        guard phase == .ready, canViewAlarm, let api = alarmAPI, let target = alarmTarget() else { return nil }
        closeAlarm()
        let session = sessionGeneration
        let store = AlarmStore(
            api: api, target: target,
            canControl: { [weak self] in self?.canControlAlarm ?? false },
            isCurrent: { [weak self] in
                guard let self else { return false }
                return sessionGeneration == session && alarmTarget() == target && canViewAlarm
            },
            // Without `ioc.view`, or while the stream is down, no live frame reaches the screen. After a refused
            // read a quiet stream would leave it hidden, so it polls until a read succeeds.
            needsPolling: { [weak self] in
                guard let self else { return false }
                return isInForeground && (!isEventStreamConnected || alarmRefusal.isRefused)
            },
            verifyAccess: { [weak self] in
                guard let self, sessionGeneration == session, isInForeground else { return }
                await verifyAlarmAccess()
            },
            sleep: pollSleep,
            onForbidden: { [weak self] in
                guard let self, sessionGeneration == session else { return }
                recheckAlarmAccess()
            },
            onUnauthorized: { [weak self] in
                guard let self, sessionGeneration == session else { return }
                invalidateSession()
            },
            devices: alarmDevicesStore(api: api as? any AlarmDevicesAPI, target: target),
            refusal: alarmRefusal,
            ackAll: alarmAckAll,
            supportsMemberContract: { [weak self] in self?.supportsAlarmMemberContract == true },
            controlGeneration: { [weak self] in self?.alarmControlGeneration ?? -1 },
            onAckAllAfterClose: { [weak self] in
                guard let self, sessionGeneration == session, canControlAlarm else { return }
                activeAlarmStore?.liveEventReceived()
            }
        )
        activeAlarmStore = store
        return store
    }

    /// Quietly checks alarm permissions while the alarm screen is open with a live stream.
    /// Reads only what the alarm needs, leaves `refreshRevision` and non-alarm state untouched,
    /// and lets only a 401 end the session. Matches Android's `verifyAlarm()`.
    func verifyAlarmAccess() async {
        guard isInForeground, phase == .ready, !isVerifyingAlarmAccess,
              activeCapabilitiesRefresh == nil,
              capabilities != nil,
              !alarmRefusal.isRefused,
              let session = sessionStore.currentSnapshot(),
              session.actor?.isEmpty == false else { return }
        let sessionGen = sessionGeneration
        let refreshSnap = currentRefreshSnapshot
        let alarmControlGen = alarmControlGeneration
        let origin = activeOrigin
        isVerifyingAlarmAccess = true
        defer { isVerifyingAlarmAccess = false }
        let answer: AlarmAccessCheck?
        do {
            answer = try await api.probeAlarmAccess(on: origin)
        } catch {
            guard !Task.isCancelled, !APIError.isCancellation(error),
                  sessionGeneration == sessionGen,
                  sessionStore.currentSnapshot() == session,
                  origin == activeOrigin,
                  phase == .ready else { return }
            if APIError.wrap(error) == .unauthorized {
                invalidateSession()
            }
            return
        }
        guard !Task.isCancelled,
              sessionGeneration == sessionGen,
              sessionStore.currentSnapshot() == session,
              origin == activeOrigin,
              phase == .ready,
              currentRefreshSnapshot == refreshSnap,
              activeCapabilitiesRefresh == nil,
              alarmControlGeneration == alarmControlGen,
              !alarmRefusal.isRefused,
              let answer,
              !answer.capabilities.isAuthOff,
              let user = answer.capabilities.user, !user.isEmpty,
              user == session.actor,
              let currentFeatures = serverFeatures,
              currentFeatures.supports(.capabilities),
              let currentCapabilities = capabilities else { return }
        applyAlarmAccessCheck(
            capabilities: answer.capabilities,
            supportsAlarmMemberAccess: answer.supportsAlarmMemberAccess,
            previousFeatures: currentFeatures,
            previousCapabilities: currentCapabilities
        )
    }

    private func applyAlarmAccessCheck(
        capabilities next: Capabilities,
        supportsAlarmMemberAccess: Bool?,
        previousFeatures: ServerFeatures,
        previousCapabilities: Capabilities
    ) {
        let alarmPermissions: Set<Permission> = [.alarmView, .alarmControl, .systemManageUsers]
        let updatedInstallation = previousCapabilities.installation
            .subtracting(alarmPermissions)
            .union(next.installation.intersection(alarmPermissions))
        let updatedCapabilities = Capabilities(
            user: previousCapabilities.user,
            installation: updatedInstallation,
            ownBudget: previousCapabilities.ownBudget,
            delegatedReceipts: previousCapabilities.delegatedReceipts,
            delegatedBudget: previousCapabilities.delegatedBudget,
            householdAvailable: previousCapabilities.householdAvailable,
            isAuthOff: previousCapabilities.isAuthOff,
            legacyRole: previousCapabilities.legacyRole
        )
        var updatedFeatures = previousFeatures
        // Version flags that cannot be read don't make a server older. Changed permissions still count.
        updatedFeatures.supportsAlarmMemberAccess = supportsAlarmMemberAccess ?? previousFeatures.supportsAlarmMemberAccess
        guard updatedFeatures != previousFeatures || updatedCapabilities != previousCapabilities else { return }
        setAuthorization(features: updatedFeatures, capabilities: updatedCapabilities)
        updateAlarmAccess()
    }

    /// hestia refused an alarm request. A check already in flight may predate the refusal, so one more follows it.
    private func recheckAlarmAccess() {
        guard let active = activeCapabilitiesRefresh, active.source == .denial,
              active.snapshot == currentRefreshSnapshot else {
            _ = beginCapabilityRefresh(source: .denial)
            return
        }
        guard queuedAlarmRecheck != active.snapshot else { return }
        queuedAlarmRecheck = active.snapshot
        Task { [weak self] in
            _ = await active.task.value
            guard let self else { return }
            if queuedAlarmRecheck == active.snapshot { queuedAlarmRecheck = nil }
            // A newer check started after the refusal, so it answers it.
            guard active.snapshot == currentRefreshSnapshot else { return }
            _ = beginCapabilityRefresh(source: .denial)
        }
    }

    /// One store per session: closing and reopening the alarm screen keeps a removal that is in flight.
    private func alarmDevicesStore(api: (any AlarmDevicesAPI)?, target: AlarmSessionTarget) -> AlarmDevicesStore? {
        guard let api, let account = presenceBinding else { return nil }
        if let open = alarmDevices, !open.isCleared, open.target == target { return open }
        alarmDevices?.clear()
        let session = sessionGeneration
        let store = AlarmDevicesStore(
            api: api, target: target,
            canManage: { [weak self] in self?.canManageAlarm ?? false },
            // While hestia refuses the alarm screen's own reads.
            isPaused: { [weak self] in self?.alarmRefusal.isRefused == true },
            isCurrent: { [weak self] in
                guard let self else { return false }
                return sessionGeneration == session && alarmTarget() == target && canViewAlarm
            },
            // The alarm screen stays open and says so; the refreshed grants decide what it still offers.
            onForbidden: { [weak self] in
                guard let self, sessionGeneration == session else { return }
                recheckAlarmAccess()
            },
            onUnauthorized: { [weak self] in
                guard let self, sessionGeneration == session else { return }
                invalidateSession()
            },
            onRemoved: { [weak self] deviceID in
                guard let self else { return }
                // Also after the session expired meanwhile: the device token outlives it, and is matched by account.
                alarmDeviceRemoved(deviceID, account: account)
                guard sessionGeneration == session else { return }
                // Removing a device can arm the alarm: hestia's status says whether it did.
                activeAlarmStore?.liveEventReceived()
            }
        )
        alarmDevices = store
        return store
    }

    /// A manager removed a presence enrollment. When it is this iPhone's own, its device token no longer
    /// carries `presence.report`: Settings asks for a fresh pairing instead of going on as if it reported.
    private func alarmDeviceRemoved(_ deviceID: String, account: PresenceBinding) {
        guard let token = try? receiptPairing.currentActiveToken(), token.credential.tokenID == deviceID,
              token.actor == account.actor, OriginMatcher.matches(token.server, account.origin) else { return }
        presence.recordWithdrawal(of: deviceID, for: account)
    }

    /// A manager removed the enrollment of the device token this session holds.
    private var isPresenceWithdrawn: Bool {
        guard let withdrawal = presence.withdrawal, let account = presenceBinding,
              let token = try? receiptPairing.currentActiveToken(),
              token.credential.tokenID == withdrawal.deviceID else { return false }
        return presence.isWithdrawn(withdrawal.deviceID, for: account)
    }

    func closeAlarm() {
        activeAlarmStore?.clear()
        activeAlarmStore = nil
    }

    /// Home opens the alarm screen for a notification tap once the session is ready and grants are known.
    var alarmScreenRequestReady: Bool { pendingAlarmScreen && phase == .ready && capabilities != nil }

    /// Whether Home may open the alarm screen for a pending tap now. Without alarm access the tap is
    /// dropped, even behind a sheet; otherwise it waits until a covering or pairing sheet is gone.
    func canOpenPendingAlarmScreen(isCovered: Bool = false) -> Bool {
        guard alarmScreenRequestReady, let tap = pendingAlarmTap else { return false }
        guard canViewAlarm, alarmPush.acceptsAlert(registrationID: tap.registrationID, at: activeOrigin) else {
            pendingAlarmTap = nil
            return false
        }
        return !isCovered && !isPairingSheetUp
    }

    /// Any pairing sheet, opened from Home, Settings, or a receipt: a notification tap never interrupts one.
    /// It counts from the request. A request whose receipt access ended before the sheet showed never shows.
    var isPairingSheetUp: Bool {
        pairingSheets.values.contains { $0.isShown || $0.accessGeneration == receiptAccessGeneration }
    }

    func pairingSheetRequested(_ id: UUID) {
        pairingSheets[id] = (receiptAccessGeneration, pairingSheets[id]?.isShown ?? false)
    }

    func pairingSheetShown(_ id: UUID) { pairingSheets[id] = (receiptAccessGeneration, true) }

    func pairingSheetDismissed(_ id: UUID) { pairingSheets[id] = nil }

    /// Consumes a pending notification tap: the store to show, or nil.
    func takePendingAlarmScreen(isCovered: Bool = false) -> AlarmStore? {
        guard canOpenPendingAlarmScreen(isCovered: isCovered) else { return nil }
        pendingAlarmTap = nil
        // The screen is already open: refresh it instead of replacing the store it shows.
        if let open = activeAlarmStore, !open.isCleared {
            open.liveEventReceived()
            return open
        }
        return makeAlarmStore()
    }

    /// App-delegate and notification-center callbacks, relayed by ``AlarmPushInbox``.
    @discardableResult
    func handleAlarmPush(_ event: AlarmPushInbox.Event) -> Bool {
        switch event {
        case .registered(let token): alarmPush.didRegister(deviceToken: token)
        case .registrationFailed: alarmPush.didFailToRegister()
        case .opened(let id):
            guard needsSessionRestore || alarmTarget() != nil,
                  alarmPush.acceptsAlert(registrationID: id, at: activeOrigin) else {
                return false
            }
            pendingAlarmTap = AlarmTap(registrationID: id)
        case .received(let id):
            // hestia checks alarm.view before it sends, so a matching alert shows even while the access is unresolved:
            // during restore, after a 401 or a failed check, or on a rollback. Only hestia's own permission list
            // without the grant hides it. Sign-out clears the registration.
            guard !isAlarmGrantGone, capabilities?.isAuthOff != true,
                  alarmPush.acceptsAlert(registrationID: id, at: activeOrigin) else { return false }
            activeAlarmStore?.liveEventReceived()
            return true
        }
        return false
    }

    private func isCurrentBudgetAPI(
        session: BoundSession,
        token: StoredReceiptDeviceToken,
        generation: Int,
        sessionGeneration expectedSession: Int,
        expectedAccess: BudgetAccess
    ) -> Bool {
        guard generation == budgetGeneration,
              expectedSession == sessionGeneration,
              budgetAccess == expectedAccess,
              let live = receiptPairing.nativeBudgetCredential(for: session.origin, session: session),
              let ownerKey = live.ownerKey else { return false }
        return live.credential.tokenID == token.credential.tokenID
            && ownerKey == token.ownerKey
            && live.credential.token == token.credential.token
    }

    private func currentBudgetReadFence() -> BudgetReadFence? {
        guard let session = sessionStore.currentSnapshot(),
              let access = budgetAccess,
              let token = receiptPairing.nativeBudgetCredential(for: session.origin, session: session),
              let ownerKey = token.ownerKey,
              !token.credential.tokenID.isEmpty, !token.credential.token.isEmpty else { return nil }
        return BudgetReadFence(
            sessionGeneration: sessionGeneration, access: access,
            tokenID: token.credential.tokenID, ownerKey: ownerKey, bearer: token.credential.token
        )
    }

    /// Any change of session, BudgetAccess, or the installed credential closes Budget.
    private func syncOpenBudgetBinding() {
        guard let store = activeBudgetStore, !store.isCleared else { return }
        guard let fence = currentBudgetReadFence(), fence == openBudgetFence else {
            closeBudget()
            return
        }
    }

    func makeBudgetStore(now: Date = Date()) -> BudgetStore? {
        guard phase == .ready else { return nil }
        closeBudget()
        guard let api = budgetAPI, let access = budgetAccess, let fence = currentBudgetReadFence() else { return nil }
        let store = BudgetStore(api: api, access: access, now: now)
        activeBudgetStore = store
        openBudgetFence = fence
        return store
    }

    func closeBudget() {
        budgetGeneration += 1
        activeBudgetStore?.clear()
        activeBudgetStore = nil
        openBudgetFence = nil
    }

    var receiptReviewEnabled = AppConfig.receiptReviewEnabledForBuild {
        didSet {
            if receiptReviewEnabled != oldValue { closeReceiptReview() }
        }
    }

    private var currentReceiptReviewCredential: StoredReceiptDeviceToken? {
        guard let session = sessionStore.currentSnapshot() else { return nil }
        return receiptPairing.receiptReviewCredential(
            for: session.origin, session: session, enabled: receiptReviewEnabled
        )
    }

    var receiptReviewAPI: (any ReceiptReviewAPI)? {
        guard phase == .ready, let api = api as? any ReceiptReviewAPI,
              let session = sessionStore.currentSnapshot(),
              ReceiptReviewGate.isEligible(enabled: receiptReviewEnabled, capabilities: capabilities),
              let token = receiptPairing.receiptReviewCredential(
                for: session.origin, session: session, enabled: receiptReviewEnabled
              ) else { return nil }
        let generation = receiptReviewGeneration
        let scope = ReceiptSessionScope(
            origin: session.origin, actor: session.actor, ownerKey: token.ownerKey, credential: token.credential
        )
        return SessionBoundReceiptReviewAPI(api: api, scope: scope, isCurrent: { [weak self] in
            self?.isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) == true
        }, onDenial: { [weak self] error in
            guard let self, handledReceiptReviewDenialGeneration != generation,
                  isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) else { return false }
            handledReceiptReviewDenialGeneration = generation
            closeReceiptReview()
            switch error {
            case .forbidden, .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken:
                handleDeviceFailure(error, used: token)
            case .api(.unauthorized):
                _ = beginCapabilityRefresh(source: .denial)
            default:
                break
            }
            return true
        }, allowsEvidence: { [weak self] in
            guard let self, isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) else { return false }
            return ReceiptReviewGate.allowsEvidence(token, features: serverFeatures, capabilities: capabilities)
        }, allowsGroupDetail: { [weak self] in
            self?.serverFeatures?.receiptDeviceGroupDetail == true
        })
    }

    private func isCurrentReceiptReviewAPI(
        session: BoundSession,
        token: StoredReceiptDeviceToken,
        generation: Int
    ) -> Bool {
        guard phase == .ready, generation == receiptReviewGeneration, session == sessionStore.currentSnapshot(),
              ReceiptReviewGate.isEligible(enabled: receiptReviewEnabled, capabilities: capabilities) else { return false }
        return token == receiptPairing.receiptReviewCredential(
            for: session.origin, session: session, enabled: receiptReviewEnabled
        )
    }

    func makeReceiptReviewStore() -> ReceiptReviewStore? {
        closeReceiptReview()
        guard let api = receiptReviewAPI, let session = sessionStore.currentSnapshot(),
              let token = receiptPairing.receiptReviewCredential(
                for: session.origin, session: session, enabled: receiptReviewEnabled
              ) else { return nil }
        let generation = receiptReviewGeneration
        let scope = ReceiptSessionScope(
            origin: session.origin, actor: session.actor, ownerKey: token.ownerKey, credential: token.credential
        )
        let store = ReceiptReviewStore(api: api, scope: scope, allowsMatching: { [weak self] in
            guard let self, isCurrentReceiptReviewAPI(session: session, token: token, generation: generation),
                  let capabilities else { return false }
            return ReceiptReviewGate.allowsMatching(token, capabilities: capabilities)
        }, allowsTransactionSearch: { [weak self] in
            guard let self, isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) else { return false }
            return ReceiptReviewGate.allowsTransactionSearch(token, features: serverFeatures, capabilities: capabilities)
        }, allowsTransactionPickerV2: { [weak self] in
            guard let self, isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) else { return false }
            return ReceiptReviewGate.allowsTransactionPickerV2(token, features: serverFeatures, capabilities: capabilities)
        }, allowsEvidence: { [weak self] in
            guard let self, isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) else { return false }
            return ReceiptReviewGate.allowsEvidence(token, features: serverFeatures, capabilities: capabilities)
        }, allowsGroupDetail: { [weak self] in
            self?.serverFeatures?.receiptDeviceGroupDetail == true
        }, allowsGroupPayment: { [weak self] in
            ReceiptReviewGate.allowsGroupPayment(
                token, features: self?.serverFeatures, capabilities: self?.capabilities
            )
        }, isCurrent: { [weak self] in
            self?.isCurrentReceiptReviewAPI(session: session, token: token, generation: generation) == true
        }, evidenceDetailCooldown: receiptPairing.evidenceDetailCooldown,
           groupDetailCooldown: receiptPairing.groupDetailCooldown, sessionCommitID: session.commitID)
        activeReceiptReviewStore = store
        return store
    }

    func closeReceiptReview() {
        receiptReviewGeneration += 1
        activeReceiptReviewStore?.clear()
        activeReceiptReviewStore = nil
    }

    var calendarAPI: (any CalendarAPI)? {
        guard serverFeatures?.supports(.calendarInstances) == true, capabilities?.canViewCalendar == true else { return nil }
        return api as? any CalendarAPI
    }

    func makeAgendaStore(calendar: Calendar = .current) -> AgendaStore? {
        guard phase == .ready, let api = calendarAPI else { return nil }
        closeAgenda()
        let session = sessionGeneration
        let store = AgendaStore(
            api: api, calendar: calendar,
            onForbidden: { [weak self] in
                guard let self, sessionGeneration == session else { return }
                closeAgenda()
                // The discarded sheet handles the denial locally. Refresh the shared grants.
                _ = beginCapabilityRefresh(source: .denial)
            },
            onUnauthorized: { [weak self] in
                guard let self, sessionGeneration == session else { return }
                invalidateSession()
            }
        )
        activeAgendaStore = store
        return store
    }

    func closeAgenda() {
        activeAgendaStore?.discard()
        activeAgendaStore = nil
    }

    var hasLights: Bool { allDevices.contains { $0.device._type == "light" } }
    var hasBlinds: Bool { allDevices.contains { $0.device._type == "blind" } }

    func makeReceiptFlow(janitor: ReceiptDraftJanitor = .shared) -> ReceiptFlow? {
        guard capabilities?.canUseReceipts == true, let api = api as? any ReceiptsAPI else { return nil }
        let session = sessionGeneration
        let access = receiptAccessGeneration
        let scope = currentReceiptScope
        let flow = ReceiptFlow(api: scopedReceiptsAPI(api, scope: scope), allowsMatching: { [weak self] in
            guard let self, hasReceiptAccess(session: session, generation: access) else { return false }
            return capabilities?.canMatchReceipts == true
        }, janitor: janitor, scope: scope,
                               isScopeCurrent: receiptScopeValidator(requiresAccess: true),
                               isCleanupScopeCurrent: receiptScopeValidator(requiresAccess: false))
        openReceiptFlow = flow
        return flow
    }

    init(api: (any HestiaAPI)? = nil,
         receiptPairing: ReceiptPairing? = nil,
         sessionStore: CredentialSessionStore = CredentialSessionStore(),
         logoutQueue: LogoutRetryQueue? = nil,
         redeemQRLogin: (@Sendable (URL, String) async throws -> QRLoginResponse)? = nil,
         events: @escaping @Sendable (SSESessionSnapshot) -> AsyncStream<EventStream.Event> = { EventStream.changes(snapshot: $0) },
         eventRetryDelay: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         presence: PresenceReporter? = nil,
         presenceWithdrawalAPI: (any PresenceWithdrawingAPI)? = nil,
         presenceWithdrawalSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         alarmAPI: (any AlarmAPI)? = nil,
         alarmPush: AlarmPushRegistrar? = nil) {
        let backendURLStore = sessionStore.backendURLStore
        let receiptPairing = receiptPairing ?? ReceiptPairing(serverURL: { backendURLStore.currentEffectiveURL() })
        self.sessionStore = sessionStore
        self.receiptPairing = receiptPairing
        let resolvedAPI = api ?? APIClient(receiptPairing: receiptPairing, sessionStore: sessionStore)
        self.api = resolvedAPI
        self.presenceWithdrawalAPI = presenceWithdrawalAPI ?? (resolvedAPI as? any PresenceWithdrawingAPI)
        self.presenceWithdrawalSleep = presenceWithdrawalSleep
        // The app's own client persists the queue in the Keychain. An injected API brings its own queue, if any.
        self.logoutQueue = logoutQueue ?? (api != nil ? nil : LogoutRetryQueue(
            send: { await resolvedAPI.remoteLogout(token: $0, origin: $1) },
            isLive: { [sessionStore] token in sessionStore.currentSnapshot()?.token == token }
        ))
        // An injected API (tests) never touches the device's location or Keychain unless it brings a reporter.
        self.presence = presence ?? (api != nil
            ? PresenceReporter(api: nil, location: InertPresenceLocation(), store: MemoryPresenceHomeStore())
            : PresenceReporter(api: resolvedAPI as? any PresenceReportingAPI, location: CoreLocationPresenceProvider(),
                               store: KeychainPresenceHomeStore(), scheduler: BackgroundPresenceRefreshScheduler.shared,
                               backgroundTasks: SystemPresenceBackgroundTasks()))
        // An injected API (tests) never prompts for notifications or registers with APNs unless it brings a registrar.
        self.alarmAPI = alarmAPI ?? (api != nil ? nil : resolvedAPI as? any AlarmAPI)
        self.alarmPush = alarmPush ?? (api != nil
            ? AlarmPushRegistrar(api: nil, permission: InertNotificationSeam(), registering: InertNotificationSeam(),
                                 store: MemoryAlarmPushStore())
            : AlarmPushRegistrar(api: resolvedAPI as? any AlarmPushAPI, permission: SystemNotificationPermission(),
                                 registering: SystemRemoteNotifications(), store: DefaultsAlarmPushStore()))
        self.redeemQRLogin = redeemQRLogin ?? QRLoginAPI().redeem
        self.makeEvents = events
        self.eventRetryDelay = eventRetryDelay
        backendURLString = backendURLStore.currentEffectiveURL().absoluteString
        tempScale = TempScale(rawValue: UserDefaults.standard.string(forKey: Self.tempScaleKey) ?? "C") ?? .celsius
        appLanguage = UserDefaults.standard.string(forKey: Self.languageKey)
        receiptPairing.bindSessionStore(sessionStore)
        receiptPairing.onRecoveredTokenInstall = { [weak presence = self.presence] token in
            // A same-slot withdrawal may have arrived after the journaled exchange.
            presence?.tokenInstalled(token.credential.tokenID, enrolledAgain: false)
            presence?.deliverPending()
        }
        self.presence.target = { [weak self] in self?.presenceTarget() }
        self.presence.onReady = { [weak self] in self?.pairForPresenceIfNeeded() }
        self.presence.isAllowed = { [weak self] in self?.presenceAllowedByCapabilities ?? false }
        self.presence.onExpired = { [weak self] in self?.replaceExpiredDeviceToken($0) }
        self.presence.onInvalid = { [weak self] in self?.replaceInvalidDeviceToken($0) }
        self.presence.onTokenAccepted = { [weak self] target in
            guard let self, let token = try? self.receiptPairing.currentActiveToken(),
                  token.credential == target.credential, OriginMatcher.matches(token.server, target.origin) else { return }
            self.receiptPairing.confirmTokenAccepted(token)
        }
        self.alarmPush.target = { [weak self] in self?.alarmTarget(forPush: true) }
        self.alarmPush.isAllowed = { [weak self] in self?.hasAlarmAccess ?? false }
        // A wake on a locked iPhone needs no session to see that it is paired again.
        self.presence.settleUnpaired()
    }

    // MARK: - Session

    /// First entry. No network until the user has actually configured a backend
    /// (so a fresh install / App Review shows a calm onboarding, not an error).
    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        receiptPairing.migrateStorageAccessibility()
        #if DEBUG
        // Screenshot/demo bootstrap: `-vesta.url <url> [-vesta.user u -vesta.pass p]`.
        // DEBUG-only — stripped from Release builds.
        if let raw = Self.launchValue("-vesta.url"), BackendURLStore.canonicalize(raw) != nil {
            if saveAndConnect(raw), let user = Self.launchValue("-vesta.user"), let pass = Self.launchValue("-vesta.pass") {
                await login(user: user, password: pass)
            }
            return
        }
        #endif
        await connect(configuredOnly: true)
    }

    #if DEBUG
    private static func launchValue(_ key: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: key), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
    #endif

    func connect() async { await connect(configuredOnly: false) }

    private func connect(configuredOnly: Bool) async {
        guard !Task.isCancelled else { return }
        let generation = sessionGeneration
        let restored: SessionRestore = needsSessionRestore ? await restoreSession() : .ready
        guard generation == sessionGeneration, !Task.isCancelled else { return }
        guard !configuredOnly || backendURLStore.hasOverride() else {
            if case .ready = restored { phase = .unconfigured }
            return
        }
        switch restored {
        case .deferred:
            return
        case .ready:
            prepareInitialAuth(features: serverFeatures)
            await finishInitialAuth(using: beginCapabilityRefresh(source: .initialAuth))
        case .verifiedLegacy(let features, let capabilities):
            prepareInitialAuth(features: nil)
            publishAuthorization(features: features, capabilities: capabilities)
            await finishInitialAuth(using: currentFence)
        }
    }

    private func restoreSession() async -> SessionRestore {
        guard !isRestoringSession else { return .deferred }
        isRestoringSession = true
        defer { isRestoringSession = false }
        do {
            switch try sessionStore.bootstrap() {
            case .ready(let retryCleanup):
                finishSessionRestore(retryCleanup: retryCleanup)
                return .ready
            case .signedOut(let retryCleanup):
                finishSessionRestore(retryCleanup: retryCleanup)
                phase = .needsAuth
                presence.refresh()
                _ = await refreshCapabilities(source: .foreground)
                return .deferred
            case .verifyLegacy(let candidate):
                return await verifyAndMigrate(candidate)
            }
        } catch {
            reportSessionStorageFailure(error)
            return .deferred
        }
    }

    private func verifyAndMigrate(_ candidate: BoundSession) async -> SessionRestore {
        let snapshot = currentRefreshSnapshot
        let attempt = authAttempt
        var features: ServerFeatures?
        let resolved: Capabilities
        do {
            let probe = try await api.probeFeatures(on: candidate.origin)
            guard isCurrentRestore(snapshot, attempt: attempt) else { return .deferred }
            features = probe
            resolved = try await api.verifyLegacySession(candidate, features: probe)
        } catch {
            guard isCurrentRestore(snapshot, attempt: attempt), !APIError.isCancellation(error) else { return .deferred }
            let failure = APIError.wrap(error)
            if failure == .unauthorized {
                // A rejected bearer stays on disk until an explicit reset or successful login.
                needsSessionRestore = false
                rejectedLegacyBearer = true
                publishAuthorization(features: features, capabilities: nil)
                phase = .needsAuth
            } else {
                phase = .failed(failure)
            }
            return .deferred
        }
        guard isCurrentRestore(snapshot, attempt: attempt), let features else { return .deferred }
        do {
            try receiptPairing.bindLegacyCredential(origin: candidate.origin, actor: resolved.user)
            let retryCleanup = try sessionStore.completeLegacyMigration(candidate, actor: resolved.user)
            finishSessionRestore(retryCleanup: retryCleanup)
            return .verifiedLegacy(features, resolved)
        } catch {
            reportSessionStorageFailure(error)
            return .deferred
        }
    }

    private func finishSessionRestore(retryCleanup: Bool) {
        retryMigrationCleanup = retryCleanup
        needsSessionRestore = false
        sessionStorageError = nil
        backendURLString = activeOrigin.absoluteString
        receiptPairing.retryInterruptedDetach()
        retryPendingLogouts()
        // Record the restored account's device-only binding for a later locked wake.
        resumePresence(presenceBinding)
        alarmPush.bind(account: presenceBinding?.accountDigest)
        if sessionStore.currentSnapshot() == nil { presence.finishInterruptedSignOut() }
        withdrawPresenceIfNeeded()
    }

    private func isCurrentRestore(_ snapshot: RefreshSnapshot, attempt: Int) -> Bool {
        !Task.isCancelled && snapshot == currentRefreshSnapshot && attempt == authAttempt
    }

    /// Onboarding / "change backend": validate, then clear local credentials before changing origin.
    @discardableResult
    func saveAndConnect(_ raw: String) -> Bool {
        sessionStorageError = nil
        guard let url = BackendURLStore.canonicalize(raw) else { return false }
        let changed = !OriginMatcher.matches(url, activeOrigin)
        do {
            let cleanup = try resetLocalSession(savingOverride: url)
            let previousOrigin = cleanup.oldSession?.origin
            let keepFeatures = !changed && (previousOrigin.map { OriginMatcher.matches($0, url) } ?? true)
            prepareInitialAuth(features: keepFeatures ? serverFeatures : nil)
            scheduleCleanup(cleanup, reconnect: true)
            return true
        } catch {
            reportSessionStorageFailure(error)
            return false
        }
    }

    func login(user: String, password: String) async {
        sessionStorageError = nil
        let attempt = beginAuthAttempt()
        let origin = activeOrigin
        await resetTask?.value
        guard isCurrent(attempt), OriginMatcher.matches(origin, activeOrigin) else { return }
        let credentials: (actor: String, token: String)
        do {
            let result = try await api.login(user: user, password: password, on: origin)
            guard result.ok, !result.user.isEmpty,
                  let token = result.token, !token.isEmpty else { throw APIError.unauthorized }
            credentials = (actor: result.user, token: token)
        } catch {
            guard isCurrent(attempt), OriginMatcher.matches(origin, activeOrigin),
                  !APIError.isCancellation(error) else { return }
            let wrapped = APIError.wrap(error)
            let mapped = wrapped == .unauthorized ? APIError.loginFailed : wrapped
            if phase == .ready { notice = mapped } else { phase = .failed(mapped) }
            return
        }
        guard isCurrent(attempt), OriginMatcher.matches(origin, activeOrigin) else { return }
        let commit: LoginCommit
        do {
            commit = try commitLogin(origin: origin, actor: credentials.actor, token: credentials.token)
        } catch {
            reportSessionStorageFailure(error)
            return
        }
        await finishInitialAuth(using: commit.hydration)
        await commit.cleanup?.value
    }

    func signIn(with payload: QRLoginPayload) async throws {
        let attempt = beginAuthAttempt()
        let target = payload.origin
        await resetTask?.value
        guard isCurrent(attempt) else { throw CancellationError() }

        let probe: ServerFeatures
        do {
            probe = try await api.probeFeatures(on: target)
        } catch {
            guard isCurrent(attempt), !APIError.isCancellation(error) else { throw CancellationError() }
            throw QRLoginError.failed
        }
        guard isCurrent(attempt) else { throw CancellationError() }
        guard probe.supports(.qrLogin) else { throw QRLoginError.unsupported }
        guard probe.qrOrigin == target else { throw QRLoginError.originMismatch }

        let result: QRLoginResponse
        do {
            result = try await redeemQRLogin(target, payload.code)
        } catch {
            guard isCurrent(attempt), !APIError.isCancellation(error) else { throw CancellationError() }
            throw (error as? QRLoginError) ?? .failed
        }
        guard isCurrent(attempt) else { throw CancellationError() }
        guard result.ok, !result.user.isEmpty, !result.token.isEmpty else { throw QRLoginError.invalidCode }

        let commit: LoginCommit
        do {
            commit = try commitLogin(origin: target, actor: result.user, token: result.token, preloadedProbe: probe)
        } catch {
            sessionStorageError = .credentialStorage
            throw APIError.credentialStorage
        }
        await finishInitialAuth(using: commit.hydration)
        await commit.cleanup?.value
    }

    private func beginAuthAttempt() -> AuthAttempt {
        authAttempt += 1
        return AuthAttempt(id: authAttempt, session: sessionGeneration)
    }

    private func isCurrent(_ attempt: AuthAttempt) -> Bool {
        !Task.isCancelled && attempt.id == authAttempt && attempt.session == sessionGeneration
    }

    private func commitLogin(origin: URL, actor: String, token: String, preloadedProbe: ServerFeatures? = nil) throws -> LoginCommit {
        if retryInvalidation { try clearInvalidatedSession() }
        let oldSession = sessionStore.currentSnapshot()
        var stagedDevice: StoredReceiptDeviceToken?
        // Preserve the V2b receipt handoff across crashes. The authoritative
        // Keychain write still precedes publishing the replacement session.
        var suspended: PresenceBinding?
        let committed: BoundSession
        do {
            committed = try sessionStore.commitAuthoritative(origin: origin, actor: actor, token: token) { replacement in
                suspended = try presence.suspendBinding(unless: PresenceBinding(session: replacement),
                                                        required: receiptPairing.mayReportPresence)
                stagedDevice = try receiptPairing.prepareForLogin(from: oldSession, to: replacement)
            }
        } catch {
            resumePresence(suspended)
            throw error
        }
        #if VESTA_UAT
        UATSeam.recordSessionJTI(for: committed.token)
        #endif
        sessionGeneration += 1
        sessionStorageError = nil
        needsSessionRestore = false
        if rejectedLegacyBearer {
            retryMigrationCleanup = sessionStore.retryLegacyMigrationCleanup()
            rejectedLegacyBearer = false
        }
        backendURLString = committed.origin.absoluteString
        prepareInitialAuth(features: preloadedProbe ?? serverFeatures)
        let detached = stagedDevice.flatMap { receiptPairing.finishStagedDetachment($0) }
        let revocable = detached?.retired == true ? nil : detached
        // Another account or server: the previous opt-in and home point do not carry over.
        if stagedDevice != nil { presence.stop(clearingOptIn: true) }
        if let oldSession, oldSession.actor != committed.actor || !OriginMatcher.matches(oldSession.origin, committed.origin) {
            receiptPairing.endSession(oldSession)
        }
        expiredPresenceSession = nil
        // Consent and home belong to one account: another user or server never inherits them.
        resumePresence(presenceBinding)
        alarmPush.bind(account: presenceBinding?.accountDigest)
        let logout = oldSession.flatMap { old -> BoundSession? in
            let sameOrigin = OriginMatcher.matches(old.origin, committed.origin)
            guard !sameOrigin || (old.actor != committed.actor && old.token != committed.token) else { return nil }
            return old
        }
        let cleanupTask = logout != nil || revocable != nil
            ? scheduleCleanup(.init(oldSession: logout, detachedDevice: revocable)) : nil
        let hydration = beginCapabilityRefresh(source: .initialAuth, preloadedProbe: preloadedProbe)
        retryPendingLogouts()
        return LoginCommit(hydration: hydration, cleanup: cleanupTask)
    }

    private func prepareInitialAuth(features: ServerFeatures?) {
        phase = .connecting
        clearAuthorization(keeping: features)
    }

    private func finishInitialAuth(using refresh: CapabilityRefresh?) async {
        guard let refresh, let fence = await refresh.task.value else { return }
        await finishInitialAuth(using: fence, refreshSnapshot: refresh.snapshot)
    }

    private func finishInitialAuth(using fence: Fence, refreshSnapshot: RefreshSnapshot? = nil) async {
        guard isCurrent(fence), matchesRefresh(refreshSnapshot) else { return }
        // The device-token report can proceed even if discovery fails or takes a while.
        presence.refresh()
        if !canViewIOC {
            phase = .ready
        } else if await loadDiscovery(failingOnTransient: true, refreshSnapshot: refreshSnapshot) == .loaded,
                  isCurrent(fence), matchesRefresh(refreshSnapshot) {
            startEvents()
        }
        guard isCurrent(fence), matchesRefresh(refreshSnapshot) else { return }
        try? await exchangeDeviceToken(reason: .automatic)
        await dropEndedPresenceOnlyOptOutIfNeeded()
        if isCurrent(fence), matchesRefresh(refreshSnapshot) {
            unenrollPresenceIfNeeded()
            pairForPresenceIfNeeded()
            alarmPush.refresh()
        }
    }

    /// Manual pair. True when this call installed or replaced the device token.
    @discardableResult
    func pairReceiptsByExchange() async throws -> Bool {
        try await exchangeDeviceToken(reason: .manual)
    }

    @discardableResult
    func signInAgainForDeviceExchange() -> Bool {
        guard receiptPairing.requiresExchangeSignIn else { return false }
        // Use the same-origin handoff so reauthentication leaves the prior device
        // token and any unresolved rotation intact.
        return saveAndConnect(activeOrigin.absoluteString)
    }

    /// True when the exchange installed or replaced the device token.
    @discardableResult
    private func exchangeDeviceToken(reason: ReceiptPairing.ExchangeReason, refreshOnDenial: Bool = true,
                                     deniedCredential: StoredReceiptDeviceToken? = nil) async throws -> Bool {
        guard phase == .ready, receiptsUseExchange, let session = sessionStore.currentSnapshot(), let capabilities
        else { return false }
        let pendingWithdrawal = presence.pendingWithdrawal
        let reenrollment = presence.reenrollAfterWithdrawal
        let replacing = reenrollment != nil && (reason == .presence || (reason == .manual && presence.isMonitoringReady))
        let withdrawing = pendingWithdrawal != nil
        let suppressPresence = withdrawing || (reenrollment != nil && !replacing)
        let presenceOnly = isPresenceOnlyAccount(capabilities: capabilities, features: serverFeatures)
        let canUsePresenceOnly = presenceOnly && serverFeatures?.supportsPresenceOnlyDeviceExchange == true
        guard withdrawing || replacing || capabilities.canUseReceipts
                || NativeBudgetGate.isEligible(enabled: nativeBudgetEnabled,
                                               features: serverFeatures, capabilities: capabilities)
                || canUsePresenceOnly
        else {
            // hestia exchanges nothing for this account, so an opt-out cannot rotate presence away: revoke the token.
            if presence.isIntentKnown(), !presence.isEnabled {
                if let token = receiptPairing.presenceCredential(for: session) {
                    try await receiptPairing.unpair(expected: token)
                }
                if presenceOnly, receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) == nil {
                    receiptPairing.clearEndedPresenceOnlyToken(for: session)
                }
            }
            return false
        }
        // An unreadable opt-in is not an opt-out: exchanging now would drop presence.report from the token.
        guard presence.isIntentKnown() else { throw DevicePairingError.storage }
        if presenceOnly, !presence.isEnabled, !withdrawing {
            if let token = receiptPairing.presenceCredential(for: session) {
                try await receiptPairing.unpair(expected: token)
            }
            if receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) == nil {
                receiptPairing.clearEndedPresenceOnlyToken(for: session)
            }
            return false
        }
        let capturedSession = sessionGeneration
        if receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) != nil {
            await dropEndedPresenceOnlyOptOutIfNeeded(startPendingPair: false)
            guard receiptPairing.pendingEndedPresenceOnlyOptOut(for: session) == nil,
                  capturedSession == sessionGeneration, session == sessionStore.currentSnapshot(),
                  !Task.isCancelled else { return false }
            if reason == .manual { requestPresencePair(false) }
        }
        let startingToken = try? receiptPairing.currentActiveToken()
        let previous = currentReceiptScope
        let reviewToken = currentReceiptReviewCredential
        defer {
            if capturedSession == sessionGeneration, session == sessionStore.currentSnapshot() {
                if previous != currentReceiptScope { receiptAccessGeneration += 1 }
                syncOpenBudgetBinding()
                if reviewToken != currentReceiptReviewCredential {
                    closeReceiptReview()
                }
            }
        }
        let withdrawal = presence.withdrawal
        let binding = presenceBinding
        var installedToken: StoredReceiptDeviceToken?
        defer {
            // Reconcile with the current intent once this exchange settles, and send a place that was
            // waiting for the newly installed bearer.
            if capturedSession == sessionGeneration, session == sessionStore.currentSnapshot() {
                // A cleanup error can leave the replacement installed and its journal ready for recovery.
                if let installedToken, let token = try? receiptPairing.currentActiveToken(),
                   installedToken.matchesBearer(token) {
                    let carriesPresence = token.issuedPermissions?.contains(Permission.presenceReport.rawValue)
                    // A removal confirmed during the exchange outlives a response issued before it.
                    let enrolledAgain = !suppressPresence && presence.isEnabled(for: binding)
                        && withdrawal == presence.withdrawal && reenrollment == presence.reenrollAfterWithdrawal
                        && carriesPresence == true
                    presence.tokenInstalled(token.credential.tokenID, enrolledAgain: enrolledAgain)
                    if replacing, let reenrollment, carriesPresence == true,
                       token.credential.tokenID != startingToken?.credential.tokenID {
                        presence.finishReenrollment(reenrollment)
                    }
                    if let pendingWithdrawal, carriesPresence == false {
                        endPresenceWithdrawal(pendingWithdrawal)
                    }
                    // A new enrollment may have no place to deliver. Check current consent
                    // and the reporting target even if authorization refreshed while the exchange settled.
                    if replacing || enrolledAgain,
                       !Task.isCancelled, presence.isEnabled(for: binding),
                       presence.pendingWithdrawal == nil, presence.reenrollAfterWithdrawal == nil,
                       presence.unsentState == nil, !presence.isUnpaired, presenceTarget() != nil {
                        presence.refresh()
                    }
                }
                presence.settleUnpaired()
                unenrollPresenceIfNeeded()
                withdrawPresenceIfNeeded()
                pairForPresenceIfNeeded()
                presence.deliverPending()
            }
        }
        // A fresh pair joins the alarm only once this iPhone can report: a silent one blocks auto-arm. A token
        // already enrolled stays so without Always, or Auto could arm with its user at home.
        // ReceiptPairing.exchange decides from the session-bound prior token it actually rotates (active, journal,
        // or rollback quarantine) vs fresh issuance (gated on `consents`), so an unbound active token can neither
        // leak enrollment across accounts nor hide this session's quarantined token.
        // Pairing by hand after Unpair can reuse the saved home.
        let manual = reason == .manual
        // After Unpair, or once this iPhone knows that hestia removed it, only the user's own action enrolls again,
        // never a foreground or a launch. It misses a removal while it sends nothing (hestia #606).
        let asked = reason == .presence
        let keepPresence = !suppressPresence && presence.isEnabled(for: binding)
        let allowRollbackPresence = !presence.isUnpaired || ((manual || asked) && presence.isMonitoringReady)
        let consents: @MainActor () -> Bool = { [presence] in
            !suppressPresence && presence.isEnabled(for: binding)
                && presence.isMonitoringReady && (manual || asked || !(presence.isUnpaired || presence.isRemoved))
        }
        let usesRetiredRenewal = reason == .retired || reason == .automatic || reason == .refresh
        let capturedPriorToken = usesRetiredRenewal ? receiptPairing.pendingRetiredRenewalToken(for: session) : nil
        let allowEndedPrior: Bool
        if let capturedPriorToken {
            let capturedAuthRevision = receiptPairing.authorizationRevision
            let capturedLifecycle = lifecycleGeneration
            let probed: Bool
            if presenceOnly {
                guard let support = await api.probePresenceOnlyDeviceExchange(on: session.origin) else {
                    guard capturedSession == sessionGeneration, session == sessionStore.currentSnapshot(),
                          !Task.isCancelled else { throw CancellationError() }
                    return false
                }
                guard capturedSession == sessionGeneration, session == sessionStore.currentSnapshot(),
                      !Task.isCancelled, isInForeground, lifecycleGeneration == capturedLifecycle,
                      capturedAuthRevision == receiptPairing.authorizationRevision,
                      receiptPairing.pendingRetiredRenewalToken(for: session) == capturedPriorToken else {
                    throw CancellationError()
                }
                guard support.supported else { return false }
                probed = support.renewalRetry
            } else {
                probed = await api.probeDeviceTokenRenewalRetry(on: session.origin)
                guard capturedSession == sessionGeneration, session == sessionStore.currentSnapshot(),
                      !Task.isCancelled, isInForeground, lifecycleGeneration == capturedLifecycle,
                      capturedAuthRevision == receiptPairing.authorizationRevision,
                      receiptPairing.pendingRetiredRenewalToken(for: session) == capturedPriorToken else {
                    throw CancellationError()
                }
            }
            allowEndedPrior = probed
            receiptPairing.renewalRetryEnabled = allowEndedPrior
        } else {
            allowEndedPrior = false
        }
        let endedPresenceAllowed = !suppressPresence && presence.isEnabled(for: binding)
            && !presence.isRemoved && !presence.isUnpaired
        do {
            return try await receiptPairing.exchange(
                session: session, capabilities: capabilities, deviceName: ReceiptPairing.deviceName,
                nativeBudgetEnabled: nativeBudgetEnabled, receiptReviewEnabled: receiptReviewEnabled, reason: reason,
                deniedCredential: deniedCredential,
                presenceOptIn: keepPresence,
                allowRollbackPresence: allowRollbackPresence,
                withdrawingPresence: suppressPresence, replacePresence: replacing,
                presenceConsent: consents,
                allowEndedPrior: allowEndedPrior,
                endedPresenceAllowed: endedPresenceAllowed,
                presenceOnly: canUsePresenceOnly,
                onPresenceDropped: { _ in presence.markRemoved() },
                didInstall: { installedToken = $0 }
            )
        } catch DeviceExchangeError.http(403, "budget_forbidden") {
            guard capturedSession == sessionGeneration, session == sessionStore.currentSnapshot(),
                  !Task.isCancelled else { throw CancellationError() }
            if refreshOnDenial { reportDenial() }
            throw DevicePairingError.receipts(.forbidden)
        }
    }

    var signOutButtonTitle: LocalizedStringResource {
        capabilities?.isAuthOff == true ? "Disconnect" : "Sign out"
    }

    @discardableResult
    func signOut() async -> Bool {
        sessionStorageError = nil
        do {
            let cleanup = try resetLocalSession()
            clearAuthorization(keeping: serverFeatures)
            phase = .needsAuth
            let task = scheduleCleanup(cleanup)
            await task.value
            return true
        } catch {
            reportSessionStorageFailure(error)
            return false
        }
    }

    private func resetLocalSession(savingOverride: URL? = nil) throws -> CleanupSnapshot {
        // Cancel in-flight sign-in even if local persistence prevents the reset.
        authAttempt += 1
        let originalOrigin = activeOrigin
        var stagedDevice: StoredReceiptDeviceToken?
        var preservesOrigin = false
        // Captured before the session is cleared: the push registration is deleted with it.
        let pushTarget = alarmTarget(forPush: true)
        var suspended: PresenceBinding?
        let oldSession: BoundSession?
        do {
            oldSession = try sessionStore.clearAuthoritative(savingOverride: savingOverride) { old in
                preservesOrigin = savingOverride.map { OriginMatcher.matches($0, old?.origin ?? originalOrigin) } ?? false
                if preservesOrigin {
                    try receiptPairing.prepareCodeReauthentication(from: old)
                } else {
                    suspended = try presence.suspendBinding(required: receiptPairing.mayReportPresence)
                    stagedDevice = try receiptPairing.stageActiveDetachment(receiptPairing.currentActiveToken())
                }
            }
        } catch {
            resumePresence(suspended)
            throw error
        }
        sessionGeneration += 1
        receiptPairing.clearDetailCooldowns()
        needsSessionRestore = false
        retryMigrationCleanup = false
        rejectedLegacyBearer = false
        retryInvalidation = false
        backendURLString = activeOrigin.absoluteString
        expiredPresenceSession = nil
        if !preservesOrigin {
            presence.stop(clearingOptIn: true)
            alarmPush.stop(target: pushTarget)
            receiptPairing.endSession(oldSession)
        }
        closeAlarm()
        let detachedDevice = preservesOrigin ? nil : receiptPairing.finishStagedDetachment(stagedDevice)
        return CleanupSnapshot(oldSession: oldSession, detachedDevice: detachedDevice)
    }

    @discardableResult
    private func scheduleCleanup(_ snapshot: CleanupSnapshot, reconnect: Bool = false) -> Task<Void, Never> {
        let previous = resetTask
        let generation = sessionGeneration
        // Push writes may still need the old session's bearer.
        let pushWrites = alarmPush.joinPendingWrites()
        let cleanup = Task { [api, receiptPairing, logoutQueue] in
            if let token = snapshot.detachedDevice { try? await receiptPairing.revokeDetached(token) }
            await pushWrites?.value
            guard let session = snapshot.oldSession else { return }
            if let logoutQueue {
                await logoutQueue.revoke(token: session.token, origin: session.origin)
            } else {
                await api.remoteLogout(token: session.token, origin: session.origin)
            }
        }
        resetTask = Task { [weak self] in
            await previous?.value
            await cleanup.value
            guard reconnect, let self, generation == sessionGeneration else { return }
            await connect()
        }
        return cleanup
    }

    /// Retries queued logouts in the background, so it never delays sign-in or sign-out.
    /// The queue compares each bearer with the current session right before sending it.
    @discardableResult
    func retryPendingLogouts() -> Task<Void, Never>? {
        guard let logoutQueue else { return nil }
        return Task { await logoutQueue.retryDue() }
    }

    private func invalidateSession(features: ServerFeatures? = nil) {
        if let current = sessionStore.currentSnapshot() { expiredPresenceSession = current }
        do {
            try clearInvalidatedSession()
        } catch {
            sessionStore.discardSnapshot()
            retryInvalidation = true
        }
        needsSessionRestore = false
        retryMigrationCleanup = false
        sessionGeneration += 1
        var featuresToKeep = features ?? serverFeatures
        featuresToKeep?.supportsAlarmMemberAccess = nil
        phase = .needsAuth
        clearAuthorization(keeping: featuresToKeep)
        closeAlarm()
        if !retryInvalidation { receiptPairing.retryInterruptedDetach() }
    }

    private func clearInvalidatedSession() throws {
        try sessionStore.clearAuthoritative { old in
            try receiptPairing.prepareCodeReauthentication(from: old)
        }
        retryInvalidation = false
    }

    private func reportSessionStorageFailure(_ error: any Error) {
        let failure = APIError.wrap(error)
        sessionStorageError = failure
        if phase == .ready { notice = failure } else { phase = .failed(failure) }
    }

    private func retrySessionPersistence() {
        if retryInvalidation {
            try? clearInvalidatedSession()
        } else if retryMigrationCleanup {
            retryMigrationCleanup = sessionStore.retryLegacyMigrationCleanup()
        }
    }

    private func cancelCapabilityRefresh() {
        refreshRevision += 1
        activeCapabilitiesRefresh?.task.cancel()
        activeCapabilitiesRefresh = nil
    }

    private func clearAuthorization(keeping features: ServerFeatures?) {
        cancelCapabilityRefresh()
        endUserRefresh()
        publishAuthorization(features: features, capabilities: nil)
        notice = nil
        showsAlarmLoss = false
    }

    // MARK: - Capabilities

    private func refreshCapabilities(source: RefreshSource) async -> Fence? {
        guard !Task.isCancelled, let refresh = beginCapabilityRefresh(source: source) else { return nil }
        return await refresh.task.value
    }

    private func beginCapabilityRefresh(source: RefreshSource, preloadedProbe: ServerFeatures? = nil) -> CapabilityRefresh? {
        let expectedPhase = phase
        guard expectedPhase == (source == .initialAuth ? .connecting : .ready)
                || (source == .foreground && expectedPhase == .needsAuth) else { return nil }
        // A denial needs an answer requested after the rejection. Explicit
        // refreshes own their follow-up work, so only like denials can share it.
        if let active = activeCapabilitiesRefresh, active.snapshot == currentRefreshSnapshot,
           source == .denial, active.source == .denial {
            return active
        }
        cancelCapabilityRefresh()
        let snapshot = currentRefreshSnapshot
        let task = Task { [weak self] in
            await self?.performCapabilityRefresh(source: source, snapshot: snapshot, phase: expectedPhase,
                                                 preloadedProbe: preloadedProbe)
        }
        let refresh = CapabilityRefresh(source: source, snapshot: snapshot, task: task)
        activeCapabilitiesRefresh = refresh
        return refresh
    }

    private func performCapabilityRefresh(source: RefreshSource, snapshot: RefreshSnapshot, phase expectedPhase: Phase,
                                          preloadedProbe: ServerFeatures?) async -> Fence? {
        defer {
            if activeCapabilitiesRefresh?.snapshot == snapshot { activeCapabilitiesRefresh = nil }
        }
        guard isCurrent(snapshot, phase: expectedPhase) else { return nil }
        var features: ServerFeatures
        do {
            if let preloadedProbe {
                features = preloadedProbe
            } else {
                features = try await api.probeFeatures(on: snapshot.origin)
            }
        } catch {
            if isCurrent(snapshot, phase: expectedPhase), source == .initialAuth, !APIError.isCancellation(error) {
                phase = .failed(APIError.wrap(error))
                presence.refresh()
            }
            return nil
        }
        guard isCurrent(snapshot, phase: expectedPhase) else { return nil }
        features.supportsAlarmMemberAccess = features.supportsAlarmMemberAccess ?? serverFeatures?.supportsAlarmMemberAccess
        // A server without member access withdraws it even while the new capability request is in flight, or if that
        // request fails. That includes a session whose earlier probes never settled it.
        var rollbackClosedAlarm = false
        if var published = serverFeatures, published.supportsAlarmMemberAccess != false,
           features.supportsAlarmMemberAccess == false {
            let hadOpenAlarm = activeAlarmStore?.isCleared == false
            published.supportsAlarmMemberAccess = false
            setAuthorization(features: published, capabilities: capabilities)
            updateAlarmAccess()
            rollbackClosedAlarm = hadOpenAlarm && !canViewAlarm
        }
        // A confirmed feature rollback is enough to stop sending exchanged bearers,
        // even if the capability request fails or stays in flight. Pause presence reporting
        // immediately too so a follow-up /api/whoami failure cannot leave a stale away place
        // queued for replay when recovery restores the token.
        // When budget/receipts HTTP is off, base probe omits `device_exchange`, so wait for
        // capabilities + the 0.133.0 probe before quarantining a presence-only (or not-yet-known) token.
        let knownNonPresenceOnly = capabilities.map { !isPresenceOnlyAccount(capabilities: $0, features: serverFeatures) } ?? false
        let deferDeviceExchangeRollback = (expectedPhase == .ready || expectedPhase == .connecting)
            && features.supports(.capabilities)
            && !features.supports(.deviceExchange)
            && !knownNonPresenceOnly
            && (serverFeatures?.supportsPresenceOnlyDeviceExchange == true
                || receiptPairing.hasStoredPresenceToken(for: sessionStore.currentSnapshot()))
        if !features.supports(.deviceExchange), !deferDeviceExchangeRollback {
            updateReceiptPairing(features: features, capabilities: nil)
            presence.pauseReporting()
        } else if deferDeviceExchangeRollback, serverFeatures?.supportsPresenceOnlyDeviceExchange != true {
            // An unknown account waiting on capabilities must not report a place until 0.133.0 is confirmed.
            presence.pauseReporting()
        } else if var published = serverFeatures,
                  (published.receiptDeviceTransactionSearch && !features.receiptDeviceTransactionSearch)
                    || (published.receiptDeviceEvidence && !features.receiptDeviceEvidence)
                    || (published.receiptDeviceTransactionPickerV2 && !features.receiptDeviceTransactionPickerV2)
                    || (published.receiptDeviceGroupDetail && !features.receiptDeviceGroupDetail)
                    || (published.supports(.budgetNativeRead) && !features.supports(.budgetNativeRead))
                    || (published.budgetDelegatedRead && !features.budgetDelegatedRead) {
            // Withdrawn receipt/budget features stop sending before the permission refresh finishes.
            let narrowedFeatures = published.supports(.budgetNativeRead) && !features.supports(.budgetNativeRead)
                ? published.features.subtracting([.budgetNativeRead])
                : published.features
            published = ServerFeatures(
                authContract: published.authContract,
                features: narrowedFeatures,
                qrOrigin: published.qrOrigin,
                isLegacy: published.isLegacy,
                receiptDeviceTransactionSearch: published.receiptDeviceTransactionSearch
                    && features.receiptDeviceTransactionSearch,
                receiptDeviceEvidence: published.receiptDeviceEvidence && features.receiptDeviceEvidence,
                receiptDeviceTransactionPickerV2: published.receiptDeviceTransactionPickerV2
                    && features.receiptDeviceTransactionPickerV2,
                receiptDeviceGroupDetail: published.receiptDeviceGroupDetail && features.receiptDeviceGroupDetail,
                budgetDelegatedRead: published.budgetDelegatedRead && features.budgetDelegatedRead,
                supportsAlarmMemberAccess: published.supportsAlarmMemberAccess,
                supportsPresenceOnlyDeviceExchange: published.supportsPresenceOnlyDeviceExchange,
                presenceOnlyRenewalRetry: published.presenceOnlyRenewalRetry
            )
            let grants = capabilities
            setAuthorization(features: published, capabilities: grants)
            updateReceiptPairing(features: published, capabilities: grants)
        }
        if expectedPhase == .needsAuth {
            publishAuthorization(features: features, capabilities: nil)
            return nil
        }
        do {
            let resolved = try await api.capabilities(on: snapshot.origin, features: features)
            guard isCurrent(snapshot, phase: expectedPhase) else { return nil }
            var preservePresenceOnlyOnProbeFailure = false
            if features.supports(.capabilities), isPresenceOnlyAccount(capabilities: resolved, features: features) {
                let support = await api.probePresenceOnlyDeviceExchange(on: snapshot.origin)
                guard isCurrent(snapshot, phase: expectedPhase) else { return nil }
                if let support {
                    let mergedFeatures = support.supported ? features.features.union([.deviceExchange]) : features.features
                    features = ServerFeatures(
                        authContract: features.authContract,
                        features: mergedFeatures,
                        qrOrigin: features.qrOrigin,
                        isLegacy: features.isLegacy,
                        receiptDeviceTransactionSearch: features.receiptDeviceTransactionSearch,
                        receiptDeviceEvidence: features.receiptDeviceEvidence,
                        receiptDeviceTransactionPickerV2: features.receiptDeviceTransactionPickerV2,
                        receiptDeviceGroupDetail: features.receiptDeviceGroupDetail,
                        budgetDelegatedRead: features.budgetDelegatedRead,
                        supportsAlarmMemberAccess: features.supportsAlarmMemberAccess,
                        supportsPresenceOnlyDeviceExchange: support.supported,
                        presenceOnlyRenewalRetry: support.supported && support.renewalRetry
                    )
                } else if serverFeatures?.supportsPresenceOnlyDeviceExchange == true {
                    features = ServerFeatures(
                        authContract: features.authContract,
                        features: features.features.union([.deviceExchange]),
                        qrOrigin: features.qrOrigin,
                        isLegacy: features.isLegacy,
                        receiptDeviceTransactionSearch: features.receiptDeviceTransactionSearch,
                        receiptDeviceEvidence: features.receiptDeviceEvidence,
                        receiptDeviceTransactionPickerV2: features.receiptDeviceTransactionPickerV2,
                        receiptDeviceGroupDetail: features.receiptDeviceGroupDetail,
                        budgetDelegatedRead: features.budgetDelegatedRead,
                        supportsAlarmMemberAccess: features.supportsAlarmMemberAccess,
                        supportsPresenceOnlyDeviceExchange: true,
                        presenceOnlyRenewalRetry: serverFeatures?.presenceOnlyRenewalRetry == true
                    )
                } else if deferDeviceExchangeRollback {
                    preservePresenceOnlyOnProbeFailure = true
                }
            } else if deferDeviceExchangeRollback {
                updateReceiptPairing(features: features, capabilities: nil)
                presence.pauseReporting()
            }
            // A foreground check that confirms the loss keeps the explanation. So does the refresh that found it.
            let keepsNotice = (source == .foreground || rollbackClosedAlarm) && showsAlarmLoss && notice == .forbidden
                && !resolved.canViewAlarm(on: features)
            if !keepsNotice, source == .foreground || source == .userPull {
                notice = nil
                showsAlarmLoss = false
            }
            publishAuthorization(features: features, capabilities: resolved,
                                 preservePresenceOnlyOnProbeFailure: preservePresenceOnlyOnProbeFailure)
            if canViewAlarm, queuedAlarmRecheck != snapshot {
                // Also with the screen closed: opening it again then only needs a read.
                alarmRefusal.isAccessConfirmed = true
                activeAlarmStore?.accessConfirmed()
            }
            return currentFence
        } catch {
            guard isCurrent(snapshot, phase: expectedPhase), !APIError.isCancellation(error) else { return nil }
            switch APIError.wrap(error) {
            case .unauthorized:
                invalidateSession(features: features)
            case .forbidden:
                refusedRefresh = snapshot
                publishAuthorization(features: features, capabilities: nil)
                pendingAlarmTap = nil
                if phase == .connecting {
                    phase = .failed(.forbidden)
                } else {
                    notice = .forbidden
                }
            case let failure:
                let preservePresenceOnly = deferDeviceExchangeRollback
                    && serverFeatures?.supportsPresenceOnlyDeviceExchange == true
                let keepColdStartPresenceOnly = deferDeviceExchangeRollback
                    && capabilities == nil
                    && receiptPairing.hasStoredPresenceOnlyToken(for: sessionStore.currentSnapshot())
                if deferDeviceExchangeRollback, !preservePresenceOnly {
                    if keepColdStartPresenceOnly {
                        // Keep a presence-only token out of quarantine across a transient cold-start failure;
                        // reporting stays paused until a successful refresh confirms 0.133.0.
                        presence.pauseReporting()
                    } else {
                        updateReceiptPairing(features: features, capabilities: nil)
                        presence.pauseReporting()
                    }
                } else {
                    narrowPublishedFeatures(probed: features, preservePresenceOnlyExchange: preservePresenceOnly)
                }
                if phase == .connecting { phase = .failed(failure) }
            }
            // A failed login check leaves the existing device-token and binding checks in place.
            if source == .initialAuth { presence.refresh() }
            return nil
        }
    }

    private func narrowPublishedFeatures(probed: ServerFeatures, preservePresenceOnlyExchange: Bool = false) {
        guard let published = serverFeatures else { return }
        var features = published.features.intersection(probed.features)
        if preservePresenceOnlyExchange, published.supports(.deviceExchange) {
            features.insert(.deviceExchange)
        }
        let narrowed = ServerFeatures(
            authContract: min(published.authContract, probed.authContract),
            features: features,
            qrOrigin: features.contains(.qrLogin) && published.qrOrigin == probed.qrOrigin ? published.qrOrigin : nil,
            isLegacy: published.isLegacy || probed.isLegacy,
            receiptDeviceTransactionSearch: published.receiptDeviceTransactionSearch && probed.receiptDeviceTransactionSearch,
            receiptDeviceEvidence: published.receiptDeviceEvidence && probed.receiptDeviceEvidence,
            receiptDeviceTransactionPickerV2: published.receiptDeviceTransactionPickerV2 && probed.receiptDeviceTransactionPickerV2,
            receiptDeviceGroupDetail: published.receiptDeviceGroupDetail && probed.receiptDeviceGroupDetail,
            budgetDelegatedRead: published.budgetDelegatedRead && probed.budgetDelegatedRead,
            supportsAlarmMemberAccess: probed.supportsAlarmMemberAccess == false ? false : published.supportsAlarmMemberAccess,
            supportsPresenceOnlyDeviceExchange: preservePresenceOnlyExchange
                ? published.supportsPresenceOnlyDeviceExchange
                : (probed.supportsPresenceOnlyDeviceExchange == false ? false : published.supportsPresenceOnlyDeviceExchange),
            presenceOnlyRenewalRetry: preservePresenceOnlyExchange ? published.presenceOnlyRenewalRetry : false
        )
        setAuthorization(features: narrowed, capabilities: capabilities)
        receiptPairing.narrowServerFeatures(narrowed)
        if calendarAPI == nil { closeAgenda() }
        syncOpenBudgetBinding()
        if receiptReviewAPI == nil { closeReceiptReview() }
        else { activeReceiptReviewStore?.updateMatchAccess() }
    }

    private func publishAuthorization(features: ServerFeatures?, capabilities published: Capabilities?,
                                      preservePresenceOnlyOnProbeFailure: Bool = false) {
        if capabilities?.canUseReceipts == true, published?.canUseReceipts != true {
            receiptAccessGeneration += 1
        }
        setAuthorization(features: features, capabilities: published)
        receiptPairing.setUnauthenticatedOrigin(published?.isAuthOff == true ? activeOrigin : nil)
        updateReceiptPairing(features: published == nil ? nil : features, capabilities: published,
                             preservePresenceOnlyOnProbeFailure: preservePresenceOnlyOnProbeFailure)
        if let published, isPresenceOnlyAccount(capabilities: published, features: features),
           features?.supportsPresenceOnlyDeviceExchange == true {
            receiptPairing.renewalRetryEnabled = features?.presenceOnlyRenewalRetry == true
        }
        if published != nil { receiptPairing.refreshStatus() }
        if calendarAPI == nil { closeAgenda() }
        syncOpenBudgetBinding()
        if receiptReviewAPI == nil { closeReceiptReview() }
        else { activeReceiptReviewStore?.updateMatchAccess() }
        applyIOCGrant(published?.canViewIOC == true)
        openReceiptFlow?.updateMatchAccess()
        // Only hestia's own permission list without presence.report ends the choice (#145). Capabilities derived from a
        // role never name it and prove nothing: reporting only pauses until the next real list.
        if hasLostGrant(.presenceReport), presence.isEnabled || presence.hasHome {
            presence.stop(clearingOptIn: true)
        } else if let published {
            resumePresence(presenceBinding)
            if receiptsUseExchange, published.installation.contains(.presenceReport), !published.isAuthOff {
                presence.deliverPending()
                presence.resumeReporting()
            } else {
                presence.pauseReporting()
            }
        } else if features?.supports(.deviceExchange) == false {
            presence.pauseReporting()
        } else if phase == .needsAuth, sessionStore.currentSnapshot() == nil,
                  receiptsUseExchange, presenceTarget() != nil {
            // In .needsAuth (after a 401 session expiry or unlocked relaunch), an active enrolled device
            // token stays live via expiredPresenceSession or presence.binding; unpause on recovery.
            presence.resumeReporting()
        }
        withdrawPresenceIfNeeded()
        updateAlarmAccess()
    }

    private func updateAlarmAccess() {
        if !canControlAlarm {
            // A choice waiting for confirmation must not come back with a later grant.
            activeAlarmStore?.cancelPendingMode()
            activeAlarmStore?.cancelAcknowledgeAll()
        }
        if !canManageAlarm {
            alarmDevices?.revokeAccess()
            activeAlarmStore?.cancelLeaveOut()
        }
        if !canViewAlarm {
            // An open screen does not just disappear: Home says why.
            if capabilities != nil, activeAlarmStore?.isCleared == false {
                notice = .forbidden
                showsAlarmLoss = true
            }
            closeAlarm()
            // A tap still waiting behind a sheet must not open the screen after a later grant.
            if capabilities != nil { pendingAlarmTap = nil }
        }
        if capabilities != nil, alarmTarget() != nil {
            // Only hestia's own permission list without alarm.view ends the choice (#143). A contract rollback keeps it,
            // and so do capabilities derived from a role: an older server or a proxy's 403 or 404 leads to those.
            // Anonymous capabilities during same-origin re-authentication say nothing about the previous actor.
            if isAlarmGrantGone, alarmPush.isEnabled || alarmPush.isBusy {
                alarmPush.stop(target: nil)
            } else {
                alarmPush.bind(account: presenceBinding?.accountDigest)
            }
        }
        // A stream that is already open keeps the contract it was opened with.
        if let openEventContract, openEventContract.version != desiredEventContract { startEvents() }
    }

    private func setAuthorization(features: ServerFeatures?, capabilities nextCapabilities: Capabilities?) {
        let controlled = canControlAlarm
        let supportedMemberContract = supportsAlarmMemberContract
        // Home controls keep the pre-0.87.0 comparison. `delegatedBudget` is not part of it,
        // so a budget-only grant change does not skip an in-flight thermostat or A/C command.
        if homeControlCapabilities(authorization.capabilities) != homeControlCapabilities(nextCapabilities) {
            capabilitiesGeneration += 1
        }
        authorization = (features, nextCapabilities)
        let contractChanged = supportedMemberContract != supportsAlarmMemberContract
        if controlled != canControlAlarm || contractChanged { alarmControlGeneration += 1 }
        if contractChanged {
            if let activeAlarmStore {
                activeAlarmStore.memberContractDidChange()
            } else if supportsAlarmMemberContract {
                alarmAckAll.isUnsupported = false
            }
        }
    }

    private func homeControlCapabilities(_ capabilities: Capabilities?) -> Capabilities? {
        capabilities.map {
            Capabilities(
                user: $0.user, installation: $0.installation, ownBudget: $0.ownBudget,
                delegatedReceipts: $0.delegatedReceipts, householdAvailable: $0.householdAvailable,
                isAuthOff: $0.isAuthOff, legacyRole: $0.legacyRole
            )
        }
    }

    private func updateReceiptPairing(features: ServerFeatures?, capabilities: Capabilities?,
                                      preservePresenceOnlyOnProbeFailure: Bool = false) {
        let previous = currentReceiptScope
        receiptPairing.setServerFeatures(features, capabilities: capabilities,
                                         preservePresenceOnlyOnProbeFailure: preservePresenceOnlyOnProbeFailure)
        if previous != currentReceiptScope { receiptAccessGeneration += 1 }
        syncOpenBudgetBinding()
        if receiptReviewAPI == nil { closeReceiptReview() }
        else { activeReceiptReviewStore?.updateMatchAccess() }
    }

    private func handleReceiptFailure(_ error: ReceiptError, scope: ReceiptSessionScope) {
        guard scope == currentReceiptScope else { return }
        handleDeviceFailure(error, used: receiptPairing.credential(for: scope.origin))
    }

    private func handleDeviceFailure(_ error: ReceiptError, used: StoredReceiptDeviceToken?) {
        if error.isAccessDenial { closeReceiptReview() }
        let reason: ReceiptPairing.ExchangeReason
        switch error {
        case .forbidden:
            notice = .forbidden
            reason = .ceilingExpansion
        case .expiredDeviceToken, .revokedDeviceToken, .invalidDeviceToken:
            guard let used else { return }
            let code: String
            switch error {
            case .expiredDeviceToken: code = "device_token_expired"
            case .revokedDeviceToken: code = "device_token_revoked"
            default: code = "device_token_invalid"
            }
            guard let rejection = receiptPairing.handleTokenRejection(used, status: 401, code: code) else { return }
            syncOpenBudgetBinding()
            receiptAccessGeneration += 1
            switch rejection {
            case .retired: reason = .retired
            case .rollback:
                presence.pauseReporting()
                _ = beginCapabilityRefresh(source: .denial)
                return
            }
        default:
            return
        }
        // Fix the denied slot and this session generation before the refresh await.
        let denied = reason == .ceilingExpansion ? used : nil
        let generation = sessionGeneration
        let lifecycle = lifecycleGeneration
        let snapshot = currentRefreshSnapshot
        guard let refresh = beginCapabilityRefresh(source: .denial) else { return }
        deviceDenialFollowUp = Task { [weak self] in
            await self?.runDeviceDenialFollowUp(
                first: refresh, snapshot: snapshot, generation: generation, lifecycle: lifecycle,
                reason: reason, denied: denied
            )
        }
    }

    static let maxDeviceDenialRetries = 3

    private static func isTransientDeviceExchangeError(_ error: any Error) -> Bool {
        if APIError.isCancellation(error) { return false }
        if error is URLError { return true }
        if case let DeviceExchangeError.http(status, _) = error {
            return status == 404 || status == 408 || status == 429 || (500...599).contains(status)
        }
        return false
    }

    private func isRetiredFollowUpCurrent(generation: Int, origin: URL, lifecycle: Int) -> Bool {
        !Task.isCancelled && isInForeground && lifecycle == lifecycleGeneration
            && phase == .ready && generation == sessionGeneration && origin == activeOrigin
            && refusedRefresh != currentRefreshSnapshot
            && receiptPairing.status == .pairAgain
            && (try? receiptPairing.currentActiveToken()) == nil
    }

    private func waitForDeviceDenialRetry(_ delay: Duration) async -> Bool {
        let id = UUID()
        let sleep = Task { [eventRetryDelay] in
            try await eventRetryDelay(delay)
        }
        deviceDenialRetrySleep?.task.cancel()
        deviceDenialRetrySleep = (id, sleep)
        defer {
            if deviceDenialRetrySleep?.id == id { deviceDenialRetrySleep = nil }
        }
        do {
            try await sleep.value
            return !Task.isCancelled && !sleep.isCancelled
        } catch {
            return false
        }
    }

    private func runDeviceDenialFollowUp(
        first: CapabilityRefresh, snapshot: RefreshSnapshot, generation: Int, lifecycle: Int,
        reason: ReceiptPairing.ExchangeReason, denied: StoredReceiptDeviceToken?
    ) async {
        var refresh: CapabilityRefresh? = first
        var retries = 0
        var backoff = Duration.seconds(1)
        while true {
            if let currentRefresh = refresh {
                let fence = await currentRefresh.task.value
                guard !Task.isCancelled, generation == sessionGeneration else { return }
                if reason == .ceilingExpansion {
                    guard let fence, isCurrent(fence), matchesRefresh(currentRefresh.snapshot),
                          let denied, receiptPairing.matchesActiveCredential(denied) else { return }
                    try? await exchangeDeviceToken(reason: reason, refreshOnDenial: false, deniedCredential: denied)
                    return
                }
                guard isRetiredFollowUpCurrent(generation: generation, origin: snapshot.origin,
                                               lifecycle: lifecycle) else { return }
                guard let fence, isCurrent(fence), matchesRefresh(currentRefresh.snapshot) else {
                    if let active = activeCapabilitiesRefresh, active.snapshot == currentRefreshSnapshot {
                        refresh = active
                        continue
                    }
                    guard retries < Self.maxDeviceDenialRetries else { return }
                    retries += 1
                    guard await waitForDeviceDenialRetry(backoff) else { return }
                    backoff = min(backoff * 2, .seconds(30))
                    guard isRetiredFollowUpCurrent(generation: generation, origin: snapshot.origin,
                                                   lifecycle: lifecycle) else { return }
                    guard let next = activeCapabilitiesRefresh ?? beginCapabilityRefresh(source: .denial) else { return }
                    refresh = next
                    continue
                }
                refresh = nil
            }
            guard isRetiredFollowUpCurrent(generation: generation, origin: snapshot.origin,
                                           lifecycle: lifecycle) else { return }
            do {
                _ = try await exchangeDeviceToken(reason: reason, refreshOnDenial: false, deniedCredential: nil)
                return
            } catch {
                guard Self.isTransientDeviceExchangeError(error),
                      isRetiredFollowUpCurrent(generation: generation, origin: snapshot.origin,
                                               lifecycle: lifecycle),
                      retries < Self.maxDeviceDenialRetries else { return }
                retries += 1
                guard await waitForDeviceDenialRetry(backoff) else { return }
                backoff = min(backoff * 2, .seconds(30))
            }
        }
    }

    /// Budget and receipts replace an ended device token on their own next request. An iPhone that only reports
    /// presence never makes one, so its report asks for the replacement.
    private func replaceExpiredDeviceToken(_ target: PresenceReportTarget) {
        guard !receiptPairing.isBusy, let token = try? receiptPairing.currentActiveToken(),
              token.credential == target.credential, OriginMatcher.matches(token.server, target.origin) else { return }
        handleDeviceFailure(.expiredDeviceToken, used: token)
    }

    private func replaceInvalidDeviceToken(_ target: PresenceReportTarget) {
        guard !receiptPairing.isBusy, let token = try? receiptPairing.currentActiveToken(),
              token.retired != true, token.renewalPrior != nil,
              token.credential == target.credential, OriginMatcher.matches(token.server, target.origin) else { return }
        handleDeviceFailure(.invalidDeviceToken, used: token)
    }

    private func applyIOCGrant(_ granted: Bool) {
        if !granted { clearIOC() }
    }

    private func clearIOC() {
        discoveryGeneration += 1
        stopEvents()
        rooms = []
        summary = nil
        homeMode = nil
        globals = nil
        klima = nil
        klimaState = nil
        recentlyChanged = []
    }

    private func reportDenial() {
        notice = .forbidden
        _ = beginCapabilityRefresh(source: .denial)
    }

    // MARK: - App lifecycle

    /// Recheck authorization before replacing the socket iOS suspended.
    func enterForeground() {
        isInForeground = true
        lifecycleGeneration += 1
        receiptPairing.migrateStorageAccessibility()
        withdrawPresenceIfNeeded()
        if didBootstrap, needsSessionRestore {
            presence.enterForeground()
            Task { [weak self] in await self?.connect(configuredOnly: true) }
            return
        }
        retrySessionPersistence()
        if !needsSessionRestore, !retryInvalidation { receiptPairing.retryInterruptedDetach() }
        if !needsSessionRestore { retryPendingLogouts() }
        // These phases may never reach the capability refresh's follow-up sample.
        switch phase {
        case .needsAuth, .failed: presence.enterForeground(refreshLocation: true)
        default: presence.enterForeground()
        }
        guard let refresh = beginCapabilityRefresh(source: .foreground) else { return }
        let lifecycle = lifecycleGeneration
        Task { [weak self] in await self?.finishForegroundRefresh(refresh, lifecycle: lifecycle) }
    }

    /// Live updates stopped in the background. A check that fails for a moment, such as during a deploy, is tried again
    /// while the app stays on screen (#148). A newer check is followed: it may fail too, or not do this follow-up.
    private func finishForegroundRefresh(_ first: CapabilityRefresh, lifecycle: Int) async {
        var refresh = first
        var backoff = Duration.seconds(1)
        while true {
            let fence = await refresh.task.value
            guard isForegroundFollowUpOwed(since: first.snapshot, lifecycle: lifecycle) else { return }
            if let fence, isCurrent(fence), matchesRefresh(refresh.snapshot) {
                // A pull to refresh may have started them already.
                if canViewIOC, refresh.snapshot == first.snapshot || eventStage == nil { startEvents() }
                try? await exchangeDeviceToken(reason: .refresh)
                await dropEndedPresenceOnlyOptOutIfNeeded()
                // A quiet alarm access check updates alarm grants without bumping refreshRevision,
                // so it must not skip the post-exchange presence or push refreshes.
                if !Task.isCancelled, isForegroundFollowUpOwed(since: refresh.snapshot, lifecycle: lifecycle),
                   matchesRefresh(refresh.snapshot) {
                    presence.refresh()
                    alarmPush.refresh()
                }
                return
            }
            if activeCapabilitiesRefresh == nil {
                do { try await eventRetryDelay(backoff) } catch { return }
                backoff = min(backoff * 2, .seconds(30))
                guard isForegroundFollowUpOwed(since: first.snapshot, lifecycle: lifecycle) else { return }
            }
            guard let next = activeCapabilitiesRefresh ?? beginCapabilityRefresh(source: .foreground) else { return }
            refresh = next
        }
    }

    private func isForegroundFollowUpOwed(since snapshot: RefreshSnapshot, lifecycle: Int) -> Bool {
        lifecycle == lifecycleGeneration && phase == .ready && snapshot.session == sessionGeneration
            && snapshot.origin == activeOrigin && refusedRefresh != currentRefreshSnapshot
    }

    /// Going to the background: drop the subscription (it would die anyway), so we
    /// don't hold a dead connection or spin reconnect attempts while suspended.
    func enterBackground() {
        isInForeground = false
        lifecycleGeneration += 1
        deviceDenialRetrySleep?.task.cancel()
        deviceDenialRetrySleep = nil
        presence.enterBackground()
        stopEvents()
    }

    /// The latest user refresh wins: it supersedes an older one (whose probe may be stuck),
    /// and the user-refresh token fences the older one's discovery so it can't overwrite newer state.
    func refresh() async {
        userRefreshToken += 1
        let token = userRefreshToken
        isRefreshing = true
        // A superseded follower can't clear its own flag (its token no longer matches).
        isRefreshFollowingNewerCheck = false
        defer { releaseUserRefresh(token) }
        await withTaskCancellationHandler {
            await performUserRefresh(token: token)
        } onCancel: {
            // A cancelled pull frees the button now, not when the request it abandoned ends.
            Task { @MainActor [weak self] in self?.releaseUserRefresh(token) }
        }
    }

    private func performUserRefresh(token: Int) async {
        guard let checked = await awaitUserRefreshCapabilities(token: token) else { return }
        let (fence, snapshot) = checked
        if !canViewIOC {
            guard isCurrent(fence), matchesRefresh(snapshot), userRefreshToken == token else { return }
            try? await exchangeDeviceToken(reason: .refresh)
            return
        }
        // Fenced by the user-refresh token, not the refresh revision: a denial permission check
        // started meanwhile must not drop this snapshot (it doesn't reload one), while a newer
        // user refresh still supersedes it. Any discovery load that starts later (a foreground
        // stream restart, a control, an event) wins by load order; session and IOC access stay
        // fenced by the discovery fence.
        guard await loadDiscovery(failingOnTransient: false, refreshSnapshot: nil, userRefresh: token) == .loaded,
              isCurrentDiscovery(fence.discovery) else { return }
        switch eventStage {
        case nil, .backingOff:
            startEvents(after: fence.discovery)
        case .opening(let openingFence) where openingFence != currentFence:
            startEvents(after: fence.discovery)
        case .opening, .connected:
            break
        }
        guard isCurrent(fence), matchesRefresh(snapshot), userRefreshToken == token else { return }
        try? await exchangeDeviceToken(reason: .refresh)
    }

    /// The permission check a user refresh finishes on. A foreground or denial check that
    /// supersedes it mid-flight is followed rather than abandoning the refresh: the refresh
    /// waits for that newer check and then loads discovery itself. It gives up on a session
    /// change, a sign-out or failed check, cancellation, or a newer user refresh.
    private func awaitUserRefreshCapabilities(token: Int) async -> (Fence, RefreshSnapshot)? {
        guard var refresh = beginCapabilityRefresh(source: .userPull) else { return nil }
        defer { if userRefreshToken == token { isRefreshFollowingNewerCheck = false } }
        while true {
            // Forward this refresh's cancellation only to its own check: a followed foreground or
            // denial check is shared and must still finish its own follow-up work.
            let capabilityTask = refresh.task
            let owned = refresh.source == .userPull
            let result = await withTaskCancellationHandler {
                await capabilityTask.value
            } onCancel: {
                if owned { capabilityTask.cancel() }
            }
            if let result, isCurrent(result), matchesRefresh(refresh.snapshot) { return (result, refresh.snapshot) }
            let current = currentRefreshSnapshot
            guard !Task.isCancelled, userRefreshToken == token, phase == .ready,
                  refresh.snapshot.session == current.session, refresh.snapshot.origin == current.origin,
                  refresh.snapshot.revision < current.revision else { return nil }
            if let newer = activeCapabilitiesRefresh, newer.snapshot == current {
                refresh = newer
                isRefreshFollowingNewerCheck = true
                continue
            }
            // The newer check has already finished; finish on what it published.
            guard capabilities != nil else { return nil }
            return (currentFence, current)
        }
    }

    @discardableResult
    func loadDiscovery(failingOnTransient: Bool = false) async -> DiscoveryOutcome {
        await loadDiscovery(failingOnTransient: failingOnTransient, refreshSnapshot: nil)
    }

    private func loadDiscovery(failingOnTransient: Bool, refreshSnapshot: RefreshSnapshot?,
                               userRefresh: Int? = nil) async -> DiscoveryOutcome {
        let fence = currentDiscoveryFence
        func isCurrentLoad() -> Bool {
            isCurrentDiscovery(fence) && matchesRefresh(refreshSnapshot)
                && (userRefresh.map { $0 == userRefreshToken } ?? true)
        }
        guard isCurrentLoad() else { return .cancelledOrStale }
        discoveryLoadsStarted += 1
        let load = discoveryLoadsStarted
        do {
            let discovery = try await api.discovery()
            guard isCurrentLoad() else { return .cancelledOrStale }
            // A load that started later already published a newer snapshot: keep it.
            guard load > publishedDiscoveryLoad else { return .loaded }
            publishedDiscoveryLoad = load
            rooms = RoomGroup.group(discovery)
            summary = discovery.summary
            homeMode = discovery.mode
            globals = discovery.globals
            klima = discovery.klima
            klimaState = discovery.klimaState
            if phase == .connecting { phase = .ready }
            return .loaded
        } catch {
            guard isCurrentLoad(), !APIError.isCancellation(error) else { return .cancelledOrStale }
            switch APIError.wrap(error) {
            case .forbidden:
                stopForIOCDenial()
                return .denied
            case .unauthorized:
                invalidateSession()
                return .unauthenticated
            case let failure:
                if failingOnTransient { fail(failure) }
                return .transientFailure
            }
        }
    }

    /// Clears `isRefreshing` if `token` is still the latest user refresh.
    private func releaseUserRefresh(_ token: Int) {
        if userRefreshToken == token { isRefreshing = false }
    }

    /// Releases the refresh flag, superseding any user refresh still in flight.
    private func endUserRefresh() {
        userRefreshToken += 1
        isRefreshing = false
        isRefreshFollowingNewerCheck = false
    }

    private func matchesRefresh(_ snapshot: RefreshSnapshot?) -> Bool {
        snapshot.map { $0 == currentRefreshSnapshot } ?? true
    }

    private func stopForIOCDenial() {
        clearIOC()
        phase = .ready
        reportDenial()
    }

    private func fail(_ error: APIError) {
        discoveryGeneration += 1
        stopEvents()
        closeBudget()
        closeReceiptReview()
        closeAgenda()
        phase = .failed(error)
    }

    // MARK: - Per-device control

    func toggle(_ item: IdentifiedDevice, on: Bool, endpoint: Int? = nil) async {
        await run(on: item) { try await $0.setSwitch(node: $1, on: on, endpoint: endpoint) }
    }

    /// - Returns: whether hestia refused it, so the slider must go back to the reported position.
    @discardableResult
    func setCover(_ item: IdentifiedDevice, percent: Int) async -> Bool {
        let value = Control.coverValue(percent: percent)
        return await run(on: item) { try await $0.setCover(node: $1, value: value) }
    }

    /// Set the target temperature — power on first (like the web UI).
    /// - Returns: whether hestia refused it, so the slider must go back to the reported target.
    @discardableResult
    func setThermostat(_ item: IdentifiedDevice, celsius: Int) async -> Bool {
        guard let node = Int(item.id) else { return false }
        return await runControl { fence in
            try await api.setThermostatPower(node: node, on: true)
            guard isCurrent(fence) else { return }
            try await api.setThermostat(node: node, celsius: celsius)
        }
    }

    /// Power on → just on. Power off → set to 4° first, then off (matches the web UI).
    func setThermostatPower(_ item: IdentifiedDevice, on: Bool) async {
        guard let node = Int(item.id) else { return }
        await runControl { fence in
            if !on {
                try await api.setThermostat(node: node, celsius: 4)
                guard isCurrent(fence) else { return }
            }
            try await api.setThermostatPower(node: node, on: on)
        }
    }

    // MARK: - Air conditioning (klima / IR)

    /// Sends `on_<mode>_<temp>` only when that setpoint is advertised in the current `klima.power_on`.
    func klimaSet(mode: String, temp: Int) async {
        let controls = KlimaControls(klima)
        guard let file = controls.file, let button = controls.setButton(mode: mode, temp: temp) else { return }
        await runKlima(file: file, button: button)
    }

    /// Sends `off` only when the current `klima.presets` advertises it.
    func klimaOff() async {
        let controls = KlimaControls(klima)
        guard let file = controls.file, let button = controls.offButton else { return }
        await runKlima(file: file, button: button)
    }

    /// Rechecks the LIVE advertisement immediately before transmitting: a discovery reload or
    /// `clearIOC` between the tap and the send must not let a withdrawn command through.
    private func runKlima(file: String, button: String) async {
        await runControl { _ in
            guard KlimaControls(klima).allows(file: file, button: button) else { return }
            try await api.sendIR(file: file, button: button)
        }
    }

    // MARK: - Whole-home

    // Whole-home sweeps are a single server-side scene, never a client-side
    // fan-out: the registry's opt-out list (exclude_from_all / per-gang
    // endpoint_exclude) is deliberately not exposed to clients, so only the
    // server can skip excluded devices/gangs (and pick level-vs-switch for
    // dimmable lights).

    func allLights(on: Bool) async {
        await runScene(on ? .lightsOn : .lightsOff)
    }

    func allBlinds(up: Bool) async {
        await runScene(up ? .blindsUp : .blindsDown)
    }

    /// Set every (non-excluded) blind to one position via the server scene. The UI
    /// works in display %, so map through the perceptual curve to a wire value here.
    /// - Returns: whether hestia refused it, so the slider must go back to the reported average.
    @discardableResult
    func setAllBlinds(percent: Int) async -> Bool {
        await runScene(.blindsSet, value: Control.coverValue(percent: percent))
    }

    /// Mean displayed openness across the blinds that report a position, for the
    /// whole-home slider to live-track. `nil` when none report yet, so the UI can
    /// park the handle at a neutral 50 % without inventing a "50 %" readout.
    var averageBlindPercent: Int? {
        let percents = allDevices
            .filter { $0.device._type == "blind" }
            .compactMap { $0.device.level.map { Control.coverPercent(value: $0) } }
        guard !percents.isEmpty else { return nil }
        return Int((Double(percents.reduce(0, +)) / Double(percents.count)).rounded())
    }

    // MARK: - Display helpers

    func formatTemp(_ celsius: Double?) -> String? {
        celsius.map { Units.format($0, scale: tempScale) }
    }

    func formatSetpoint(_ celsius: Int) -> String {
        Units.format(setpoint: celsius, scale: tempScale)
    }

    // MARK: - Helpers

    @discardableResult
    private func run(on item: IdentifiedDevice, _ action: @Sendable (any HestiaAPI, Int) async throws -> Void) async -> Bool {
        guard let node = Int(item.id) else { return false }
        return await runControl { _ in try await action(api, node) }
    }

    @discardableResult
    private func runScene(_ op: Components.Schemas.SceneRequest.OpPayload, value: Int? = nil) async -> Bool {
        await runControl { _ in try await api.scene(op, value: value) }
    }

    /// - Returns: whether hestia refused the command, also when the access has changed since it was sent.
    @discardableResult
    private func runControl(_ action: (Fence) async throws -> Void) async -> Bool {
        let fence = currentFence
        guard !Task.isCancelled else { return false }
        do {
            try await action(fence)
            guard isCurrent(fence) else { return false }
            if notice == .commandRefused { notice = nil }
            await loadDiscovery(failingOnTransient: true)
            return false
        } catch {
            let failure = APIError.wrap(error)
            let refused = failure == .forbidden || failure == .http(400)
            guard isCurrent(fence), !APIError.isCancellation(error) else { return refused }
            switch failure {
            case .forbidden: reportDenial()
            case .unauthorized: invalidateSession()
            case .http(400):
                // hestia answers and refuses only this command. The device may be gone from a newer list.
                // Only the explanation of lost alarm access is worth more than this message.
                if !(showsAlarmLoss && notice == .forbidden) { notice = .commandRefused }
                await loadDiscovery(failingOnTransient: false)
            default: fail(failure)
            }
            return refused
        }
    }

    private func stopEvents() {
        eventTask?.cancel()
        eventTask = nil
        eventRunID = nil
        eventStage = nil
        openEventContract = nil
    }

    var isEventStreamConnected: Bool {
        if case .connected = eventStage { true } else { false }
    }

    /// Request the live alarm frame only when the session has access to the alarm.
    private var desiredEventContract: String? { canViewAlarm ? AlarmContract.liveEventVersion : nil }

    private func startEvents(after snapshot: DiscoveryFence? = nil) {
        guard isInForeground, phase == .ready, canViewIOC else { return }
        stopEvents()
        let id = UUID()
        eventRunID = id
        eventStage = .opening(currentFence)
        eventTask = Task { [weak self] in
            guard let self else { return }
            await runEvents(id: id, initialSnapshot: snapshot)
        }
    }

    /// SSE carries future events. Each connection starts with a current snapshot
    /// to catch up on changes made while the socket was closed.
    private func runEvents(id: UUID, initialSnapshot: DiscoveryFence?) async {
        defer {
            if eventRunID == id { stopEvents() }
        }
        var snapshot = initialSnapshot
        var backoff = Duration.seconds(1)
        while !Task.isCancelled, eventRunID == id, canViewIOC {
            let streamFence = currentDiscoveryFence
            eventStage = .opening(currentFence)
            let outcome: DiscoveryOutcome
            if let initial = snapshot {
                guard isCurrentDiscovery(initial) else { return }
                snapshot = nil
                outcome = .loaded
            } else {
                outcome = await loadDiscovery()
            }
            switch outcome {
            case .loaded:
                guard await consumeEvents(id: id, fence: streamFence, backoff: &backoff) else { return }
            case .transientFailure:
                break
            case .denied, .unauthenticated, .cancelledOrStale:
                return
            }
            guard isCurrentDiscovery(streamFence), eventRunID == id else { return }
            eventStage = .backingOff
            do {
                try await eventRetryDelay(backoff)
            } catch {
                return
            }
            backoff = min(backoff * 2, .seconds(30))
        }
    }

    /// Returns whether the current IOC subscription may reconnect.
    private func consumeEvents(id: UUID, fence: DiscoveryFence, backoff: inout Duration) async -> Bool {
        guard isCurrentDiscovery(fence), eventRunID == id else { return false }
        let session = sessionStore.currentSnapshot()
        let contract = desiredEventContract
        openEventContract = (contract, id)
        let snapshot = SSESessionSnapshot(origin: session?.origin ?? activeOrigin, session: session,
                                          contractVersion: contract)
        for await event in makeEvents(snapshot) {
            guard isCurrentDiscovery(fence), eventRunID == id else { return false }
            switch event {
            case .connected:
                eventStage = .connected
                backoff = .seconds(1)
                // Alarm frames sent while the stream was down are lost, and polling stops now.
                activeAlarmStore?.liveEventReceived()
            case .change(let node):
                if let node { markChanged(String(node)) }
                switch await loadDiscovery() {
                case .loaded: continue
                case .transientFailure: return true
                case .denied, .unauthenticated, .cancelledOrStale: return false
                }
            case .alarm:
                activeAlarmStore?.liveEventReceived()
            case .forbidden:
                stopForIOCDenial()
                return false
            case .unauthorized:
                invalidateSession()
                return false
            }
        }
        return true
    }

    /// Flag a node as just-changed, then clear it after a beat so the UI can fade
    /// a brief highlight.
    private func markChanged(_ id: String) {
        recentlyChanged.insert(id)
        let fence = currentDiscoveryFence
        Task {
            try? await Task.sleep(for: .milliseconds(1400))
            guard currentDiscoveryFence == fence else { return }
            recentlyChanged.remove(id)
        }
    }
}
