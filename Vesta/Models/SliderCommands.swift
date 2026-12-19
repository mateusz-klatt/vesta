/// Tracks editing and in-flight commands for a slider so neither a refused command
/// nor a concurrent reload or SSE snapshot moves the handle under the user's finger
/// or fights a newer command from the same slider, while reconciling any external
/// update that arrived mid-flight once the slider becomes idle again.
struct SliderCommands {
    private var latest = 0
    private var inFlight = 0
    private var hasDeferredExternalUpdate = false
    var isEditing = false

    var isSending: Bool { inFlight > 0 }
    var mayApplyExternalUpdate: Bool { !isEditing && !isSending }

    mutating func start() -> Int {
        latest += 1
        inFlight += 1
        hasDeferredExternalUpdate = false
        return latest
    }

    /// Returns `true` when an external update can be applied immediately. Otherwise remembers
    /// that a newer server value arrived while dragging or sending so it can be reconciled once idle.
    mutating func shouldApplyExternalUpdate() -> Bool {
        if mayApplyExternalUpdate {
            hasDeferredExternalUpdate = false
            return true
        }
        hasDeferredExternalUpdate = true
        return false
    }

    /// Marks one in-flight command complete. Returns `true` when the slider is now idle and
    /// must reconcile an external update that was deferred while sending.
    mutating func finish() -> Bool {
        if inFlight > 0 { inFlight -= 1 }
        guard mayApplyExternalUpdate, hasDeferredExternalUpdate else { return false }
        hasDeferredExternalUpdate = false
        return true
    }

    func mayReset(after command: Int) -> Bool { !isEditing && command == latest }
}
