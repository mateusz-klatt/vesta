/// Decides whether a refused command may move its slider back to the value that hestia reports:
/// not under the user's finger, and not after a newer command from the same slider.
struct SliderCommands {
    private var latest = 0
    var isEditing = false

    mutating func start() -> Int {
        latest += 1
        return latest
    }

    func mayReset(after command: Int) -> Bool { !isEditing && command == latest }
}
