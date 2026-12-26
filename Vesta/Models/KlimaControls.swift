import Foundation

/// What the A/C card may send, derived only from Hestia's current `klima` advertisement.
///
/// Hestia's `/api/ir` forwards any button name to the transmitter, but its optimistic `klima_state`
/// only understands advertised programs (`power_on`) and presets, so the client must never send
/// anything else: `off` only when `presets` lists it, and `on_<mode>_<temp>` only for a learned
/// setpoint of an advertised mode. Mirrors Vesta Android's `HestiaAirConditioning`.
struct KlimaControls: Equatable, Sendable {
    static let offPreset = "off"

    let file: String?
    let programs: [String: [Int]]
    let presets: Set<String>

    init(_ klima: Components.Schemas.Klima?) {
        // A blank file name is no IR file at all (Android's `klimaText()` rejects it the same way).
        let file = klima?.file
        self.file = (file?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) ? nil : file
        programs = klima?.powerOn?.additionalProperties ?? [:]
        presets = Set(klima?.presets ?? [])
    }

    /// Whether the A/C card has anything to control: an IR file and at least one advertised program.
    var isAvailable: Bool { file != nil && !programs.isEmpty }

    /// Whether **Turn off** can be sent: the IR file is known and `off` is an advertised preset.
    var canTurnOff: Bool { offButton != nil }

    /// The preset button for **Turn off**, or `nil` when `off` is not advertised.
    var offButton: String? {
        file != nil && presets.contains(Self.offPreset) ? Self.offPreset : nil
    }

    /// The program button for `mode` at `temp`, or `nil` unless that exact setpoint is advertised.
    func setButton(mode: String, temp: Int) -> String? {
        guard file != nil, programs[mode]?.contains(temp) == true else { return nil }
        return Control.klimaButton(mode: mode, temp: temp)
    }

    /// Whether this advertisement still allows sending `button` from `file` — the last check right
    /// before transmitting, so a command resolved against an older advertisement is never sent.
    func allows(file: String, button: String) -> Bool {
        guard self.file == file else { return false }
        if button == Self.offPreset { return canTurnOff }
        let prefix = "on_"
        guard button.hasPrefix(prefix) else { return false }
        let program = button.dropFirst(prefix.count)
        guard let split = program.lastIndex(of: "_"), let temp = Int(program[program.index(after: split)...]) else {
            return false
        }
        return setButton(mode: String(program[..<split]), temp: temp) == button
    }

    static func statusAccessibilityValue(
        power: Bool,
        modeLabel: String?,
        formattedTemp: String?,
        onLabel: String,
        offLabel: String
    ) -> String {
        guard power else { return offLabel }
        return [onLabel, modeLabel, formattedTemp].compactMap { $0 }.joined(separator: " · ")
    }
}
