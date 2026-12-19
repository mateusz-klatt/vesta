/// Tracks editing and in-flight commands for a slider so neither a refused command
/// nor a concurrent reload or SSE snapshot moves the handle under the user's finger
/// or fights a newer command from the same slider.
struct SliderCommands {
    private var latest = 0
    private var inFlight = 0
    var isEditing = false

    var isSending: Bool { inFlight > 0 }
    var mayApplyExternalUpdate: Bool { !isEditing && !isSending }

    mutating func start() -> Int {
        latest += 1
        inFlight += 1
        return latest
    }

    mutating func finish() {
        if inFlight > 0 { inFlight -= 1 }
    }

    func mayReset(after command: Int) -> Bool { !isEditing && command == latest }
}
