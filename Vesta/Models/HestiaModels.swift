import Foundation

// Domain types are the generated OpenAPI schemas (from Vesta/openapi.json).
// These thin aliases + grouping helpers keep the views readable.

typealias Device = Components.Schemas.DeviceInfo
typealias Globals = Components.Schemas.Globals
typealias Summary = Components.Schemas.Summary

/// A device addressed for the UI (the discovery map is keyed by node id).
struct IdentifiedDevice: Identifiable, Sendable {
    let id: String
    let device: Device

    // A resource's locale selects the translation language. String's direct
    // locale argument only controls formatting, ignoring the in-app picker.
    func displayName(locale: Locale) -> String {
        device.name ?? String(localized: LocalizedStringResource("Node \(id)", locale: locale))
    }
}

/// Devices grouped by their registry room, for the Rooms view.
struct RoomGroup: Identifiable, Sendable {
    let id: String          // room name (or "" for unassigned)
    var devices: [IdentifiedDevice]
    var name: String { name(locale: .current) }

    func name(locale: Locale) -> String {
        id.isEmpty ? String(localized: LocalizedStringResource("No room", locale: locale)) : id
    }

    static func group(_ discovery: Components.Schemas.Discovery) -> [RoomGroup] {
        let items = discovery.devices.additionalProperties
            .map { IdentifiedDevice(id: $0.key, device: $0.value) }
            .sorted { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }
        let byRoom = Dictionary(grouping: items) { $0.device.room ?? "" }
        return byRoom
            .map { RoomGroup(id: $0.key, devices: $0.value) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }
}

/// The Home overview combines discovery counters and mode with the signed-in account.
struct HomeOverview: Equatable, Sendable {
    let devices: Int
    let confirmed: Int
    let unknown: Int
    /// Hestia's mode (e.g. "standalone"), shown verbatim; nil when the server sends a blank one.
    let mode: String?
    let accountLabel: String?

    init(devices: Int, confirmed: Int, unknown: Int, mode: String?, accountLabel: String? = nil) {
        self.devices = devices
        self.confirmed = confirmed
        self.unknown = unknown
        self.mode = Self.nonBlank(mode)
        self.accountLabel = Self.nonBlank(accountLabel)
    }

    /// nil until a discovery snapshot has supplied the counters.
    init?(summary: Summary?, mode: String?, accountLabel: String? = nil) {
        guard let summary else { return nil }
        self.init(devices: summary.total, confirmed: summary.confirmed, unknown: summary.unknown,
                  mode: mode, accountLabel: accountLabel)
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension Globals {
    /// Outdoor temperature and humidity come from one 433 feeder whose battery flag
    /// rides along: show the block if any of the three has something to say, so a low
    /// battery still shows while the reading is momentarily absent.
    var hasOutdoorReading: Bool {
        outdoorTemp != nil || outdoorHumidity != nil || outdoorBatteryOk == false
    }

    /// Whether the Home header has anything to render; without a reading it would be an empty card.
    var hasHeaderContent: Bool {
        cribTemp != nil || hasOutdoorReading
    }
}
