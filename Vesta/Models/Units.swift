import Foundation

/// Display unit for temperatures. The control protocol is always Celsius; this
/// only affects how values are shown.
enum TempScale: String, CaseIterable, Sendable, Identifiable {
    case celsius = "C"
    case fahrenheit = "F"
    var id: String { rawValue }
}

enum Units {
    /// Format an ambient/measured temperature (Celsius) in the chosen scale.
    static func format(_ celsius: Double, scale: TempScale) -> String {
        switch scale {
        case .celsius: return String(format: "%.1f°", celsius)
        case .fahrenheit: return String(format: "%.0f°F", celsius * 9 / 5 + 32)
        }
    }

    /// Format an integer setpoint (Celsius) in the chosen scale.
    static func format(setpoint celsius: Int, scale: TempScale) -> String {
        switch scale {
        case .celsius: return "\(celsius)°"
        case .fahrenheit: return "\(Int((Double(celsius) * 9 / 5 + 32).rounded()))°F"
        }
    }
}

/// Pure control-math helpers (extracted so they are unit-testable).
enum Control {
    // Blind position scale — the mapping between hestia's wire `cover` value (0–99,
    // what the device speaks) and the displayed openness % on the slider. Deliberately
    // NON-LINEAR to match how venetian blinds open: the slats stack/curl as the blind
    // raises, so perceived openness LAGS the wire value (commanding ~64 looks half-open).
    // The bottom is a dead-zone — wire 0 is the only fully-closed/opaque state, any small
    // lift (≈ wire 10) already lets light through, and 1–9 look the same. Ported one-for-one
    // from hestia's ui/src/render/cover.ts so Vesta's slider reads the same % as the web UI
    // (the low-level `cover` op itself stays raw wire 0–99).
    private static let blindVisibleWire = 10.0                       // smallest wire "open a crack" (1–9 look identical)
    private static let blindOpenWire = 99.0                          // fully open
    private static let blindSpan = blindOpenWire - blindVisibleWire  // 89
    private static let blindExp = 1.4                                // perceived-openness curve; >1 because openness lags wire

    /// Map a 0…100 % UI position to hestia's 0…99 cover value.
    static func coverValue(percent: Int) -> Int {
        let p = Double(max(0, min(100, percent)))
        if p <= 0 { return 0 }                          // fully closed
        if p <= 1 { return Int(blindVisibleWire) }      // first step above closed → the see-through crack
        return Int((blindVisibleWire + blindSpan * pow((p - 1) / 99, 1 / blindExp)).rounded())
    }

    /// Map hestia's 0…99 cover value back to a 0…100 % position.
    static func coverPercent(value: Int) -> Int {
        let w = Double(max(0, min(99, value)))
        if w <= 0 { return 0 }                          // fully closed, opaque
        let t = min(1, max(0, (w - blindVisibleWire) / blindSpan))  // 1–9 → 0 → the 1 % floor
        return Int((1 + 99 * pow(t, blindExp)).rounded())
    }

    /// The idempotent A/C IR signal name, e.g. `on_cool_22`.
    static func klimaButton(mode: String, temp: Int) -> String {
        "on_\(mode)_\(temp)"
    }

    /// Slider bounds for a mode's learned setpoints, or `nil` when there are fewer than two distinct
    /// values: SwiftUI's `Slider` traps on an empty span (min == max), so a single setpoint is shown
    /// as a fixed value instead.
    static func klimaSliderRange(temps: [Int]) -> ClosedRange<Int>? {
        guard let low = temps.min(), let high = temps.max(), low < high else { return nil }
        return low...high
    }

    /// The setpoint the A/C card shows: the sole learned value when there is only one, the current
    /// value while it stays inside the learned span, otherwise the lowest learned value; `nil` when
    /// the mode has no learned setpoints. An in-span degree that was never learned is shown but not
    /// sent: `KlimaControls.setButton` only accepts advertised setpoints, so Set is disabled there.
    static func klimaTarget(temps: [Int], current: Int) -> Int? {
        guard let low = temps.min(), let high = temps.max() else { return nil }
        return (low...high).contains(current) && low < high ? current : low
    }

    /// Legacy role mapping for callers that do not have a capability snapshot.
    static func isReadOnly(role: String?) -> Bool {
        !Capabilities.fromLegacyRole(role: role, user: nil).canControlIOC
    }

    static func canAddReceipts(role: String?) -> Bool {
        Capabilities.fromLegacyRole(role: role, user: nil).canUseReceipts
    }
}

/// Freshness of a node-less globals sensor sample (crib / outdoor): how old the last
/// reading is and whether it — or the sensor's battery — should be flagged. Ported from
/// hestia's `freshnessMeta` (ui/src/render/format.ts) so the badge means the same thing
/// on both surfaces. Pure so it's unit-testable; the "N ago" wording is left to the OS.
enum Freshness {
    /// No sample for this long → the reading reads as stale. Matches hestia's `STALE_MS`:
    /// generous enough to clear every feeder's cadence (local 433 ≈1/min, Open-Meteo ≈1/10min,
    /// baby-monitor ≈1/90s) without false alarms, tight enough to catch a sensor that has gone
    /// silent (dead battery / out of range / offline).
    static let staleAfter: TimeInterval = 15 * 60

    struct Result: Equatable {
        /// Parsed instant of the last sample; nil when never sampled or the stamp won't parse.
        var sampledAt: Date?
        /// Seconds since that sample (nil when `sampledAt` is nil).
        var age: TimeInterval?
        /// Older than ``staleAfter``.
        var isStale: Bool
        /// Battery flag explicitly `false` — the local 433 sensor is running low.
        var batteryLow: Bool
        /// Stale reading OR low battery — the badge should be flagged (red).
        var warn: Bool { isStale || batteryLow }
        /// Something worth rendering: a sample to age, or a low battery to warn about.
        /// A never-sampled sensor with a fine battery yields nothing (the "—" reading already says so).
        var hasBadge: Bool { sampledAt != nil || batteryLow }
    }

    /// Evaluate a sample stamp (+ optional battery flag) against `now`. `now` is injected
    /// for deterministic tests; the live UI passes the wall clock.
    static func evaluate(ts: String?, batteryOk: Bool?, now: Date) -> Result {
        var sampledAt: Date?
        var age: TimeInterval?
        var isStale = false
        if let ts, let sampled = parse(ts) {
            sampledAt = sampled
            let seconds = now.timeIntervalSince(sampled)
            age = seconds
            isStale = seconds > staleAfter
        }
        return Result(sampledAt: sampledAt, age: age, isStale: isStale, batteryLow: batteryOk == false)
    }

    /// Parse hestia's `…Z` UTC ISO-8601 sample stamp (e.g. `2026-06-22T08:00:00Z`).
    static func parse(_ ts: String) -> Date? {
        try? Date(ts, strategy: .iso8601)
    }
}

/// A multi-gang switch's individual channels (e.g. a 2-gang wall plate where one
/// rocker is the ceiling light and the other a wall lamp). A plain single-gang
/// device has no `endpoints` and is driven by its aggregate `switch` instead.
enum Gangs {
    struct Gang: Equatable, Identifiable {
        let key: Int        // hestia endpoint channel (1 or 2)
        let name: String    // server-defined channel name, may be empty
        let on: Bool
        var id: Int { key }
    }

    /// Ordered channels for a device, or `[]` when it's a single-gang switch.
    static func list(states: [String: Bool]?, names: [String: String]?) -> [Gang] {
        guard let states, !states.isEmpty else { return [] }
        let names = names ?? [:]
        return states.keys
            .compactMap(Int.init)
            .sorted()
            .map { Gang(key: $0, name: names[String($0)] ?? "", on: states[String($0)] ?? false) }
    }
}

/// How a blind position should read: fully lowered, fully raised, or a %.
enum BlindState: Equatable {
    case lowered
    case raised
    case partial(Int)

    static func from(percent: Int) -> BlindState {
        if percent <= 0 { return .lowered }
        if percent >= 100 { return .raised }
        return .partial(percent)
    }
}

enum Lang {
    /// Whether a BCP-47 language code is written right-to-left (ar/fa/he/…).
    static func isRTL(_ code: String) -> Bool {
        Locale.Language(identifier: code).characterDirection == .rightToLeft
    }

    /// The language's own name (autonym), e.g. de → "Deutsch", ja → "日本語".
    static func autonym(_ code: String) -> String {
        let name = Locale(identifier: code).localizedString(forIdentifier: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// A representative flag emoji for the language (best-effort country).
    static func flag(_ code: String) -> String {
        guard let region = regionByLanguage[code] else { return "🌐" }
        return region.unicodeScalars.reduce(into: "") { acc, scalar in
            if let flagScalar = Unicode.Scalar(127_397 + scalar.value) { acc.unicodeScalars.append(flagScalar) }
        }
    }

    private static let regionByLanguage: [String: String] = [
        "ar": "SA", "bn": "BD", "bs": "BA", "cs": "CZ", "da": "DK", "de": "DE",
        "el": "GR", "en": "GB", "es": "ES", "fa": "IR", "fi": "FI", "fil": "PH",
        "fr": "FR", "ga": "IE", "he": "IL", "hi": "IN", "hr": "HR", "hu": "HU",
        "hy": "AM", "id": "ID", "is": "IS", "it": "IT", "ja": "JP", "ko": "KR",
        "lt": "LT", "lv": "LV", "ms": "MY", "my": "MM", "nb": "NO", "nl": "NL",
        "pl": "PL", "pt-BR": "BR", "ro": "RO", "ru": "RU", "sk": "SK", "sq": "AL",
        "sr-Latn": "RS", "sv": "SE", "sw": "KE", "th": "TH", "tr": "TR", "uk": "UA",
        "vi": "VN", "zh-Hans": "CN", "zh-Hant": "TW",
    ]
}
