import Foundation

/// The destructive confirmation shown before **Unpair phone**, mirroring Vesta Android's
/// `HestiaUnpairConfirmation`: unpairing revokes this iPhone's credential on Hestia, so it is always confirmed.
///
/// A request belongs to the receipt access generation it was made in. A newer account or permission set, or a
/// pairing status other than paired, discards it. Each request can be confirmed once, whatever order the alert
/// runs its action and dismissal in, so a double tap unpairs only once.
struct UnpairConfirmation: Equatable, Sendable {
    struct Request: Equatable, Sendable {
        fileprivate let id: Int
        fileprivate let accessGeneration: Int
    }

    /// Shown under the title unless the credential also opens the budget, as on Android.
    static let consequence: LocalizedStringResource = "This phone will lose access to receipts."

    private var pending: Request?
    private var lastID = 0
    private var confirmedID: Int?

    /// Asks for confirmation. Ignored unless this iPhone is paired and no pairing work is running.
    mutating func request(accessGeneration: Int, isPaired: Bool, isBusy: Bool) {
        guard isPaired, !isBusy else { return }
        lastID += 1
        pending = Request(id: lastID, accessGeneration: accessGeneration)
    }

    /// The request to present now, or `nil` once it is answered or belongs to an older generation or status.
    func presented(accessGeneration: Int, isPaired: Bool) -> Request? {
        guard isPaired, let pending, pending.accessGeneration == accessGeneration else { return nil }
        return pending
    }

    /// Cancel, or the alert closing by itself.
    mutating func dismiss() {
        pending = nil
    }

    /// Whether `request` may unpair now: true once per request, and only while it still belongs to the current
    /// generation, this iPhone is paired, and no pairing work is running. A stale request is dismissed; while
    /// pairing work runs the question stays open (the view disables its confirm button meanwhile), as on Android.
    mutating func confirm(_ request: Request, accessGeneration: Int, isPaired: Bool, isBusy: Bool) -> Bool {
        guard confirmedID != request.id, request.accessGeneration == accessGeneration, isPaired else {
            if pending?.id == request.id { pending = nil }
            return false
        }
        guard !isBusy else { return false }
        if pending?.id == request.id { pending = nil }
        confirmedID = request.id
        return true
    }

    /// The alert message: the receipts consequence, or none when the credential also opens the budget
    /// or only reports presence.
    static func message(includesBudget: Bool, includesReceipts: Bool = true) -> LocalizedStringResource? {
        includesBudget || !includesReceipts ? nil : consequence
    }
}
