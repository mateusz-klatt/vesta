import SwiftUI

/// Live environment, A/C, whole-home controls and devices grouped by room.
/// Devices briefly highlight on live events.
struct HomeView: View {
    @Environment(AppState.self) private var app
    @Environment(\.calendar) private var calendar
    @State private var showSettings = false
    @State private var pairingPresentation = ReceiptPairingPresentation()
    @State private var receiptFlow: (flow: ReceiptFlow, accessGeneration: Int)?
    @State private var budgetStore: BudgetStore?
    @State private var reviewStore: ReceiptReviewStore?
    @State private var agendaStore: AgendaStore?
    @State private var alarmStore: AlarmStore?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let notice = app.notice {
                        Label { Text(notice.message) } icon: { Image(systemName: "exclamationmark.circle") }
                            .foregroundStyle(Theme.textSecondary)
                    } else if !app.canViewIOC {
                        Label("You don’t have access to rooms.", systemImage: "lock")
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if let notice = app.budgetPairingNotice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                            .accessibilityIdentifier("budget.pairAgain")
                    }
                    if !app.canViewIOC {
                        VStack(alignment: .leading, spacing: 6) {
                            SignedInAccountRow(accountLabel: HomeOverview.nonBlank(app.capabilities?.user))
                            Button("Refresh") { Task { await app.refresh() } }
                                .buttonStyle(.bordered)
                                .disabled(app.isRefreshing)
                                .padding(.top, 4)
                        }
                        .font(.subheadline)
                        .foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .vestaCard()
                    }
                    if app.canViewIOC {
                        if let globals = app.globals, globals.hasHeaderContent {
                            GlobalsHeader(globals: globals)
                        }
                        if let overview = app.homeOverview {
                            HomeOverviewCard(overview: overview)
                        }
                        if let klima = app.klima, klima.file != nil,
                           KlimaControls(klima).isAvailable {
                            KlimaCard(klima: klima, state: app.klimaState)
                        }
                        if app.hasLights || app.hasBlinds {
                            WholeHomeCard()
                        }
                        ForEach(app.rooms) { room in
                            RoomCard(room: room)
                        }
                    }
                }
                .padding()
            }
            .background(Theme.background)
            .navigationTitle("Rooms")
            .toolbar {
                if app.receiptReviewAPI != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { reviewStore = app.makeReceiptReviewStore() } label: {
                            Image(systemName: "doc.text.magnifyingglass")
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel("Review receipts")
                    }
                }
                if app.budgetAPI != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { budgetStore = app.makeBudgetStore() } label: {
                            Image(systemName: "chart.pie")
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel("Budget")
                    }
                }
                if app.receiptsAPI != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            if app.canCaptureReceipt {
                                if let flow = app.makeReceiptFlow() {
                                    receiptFlow = (flow, app.receiptAccessGeneration)
                                }
                            } else {
                                pairingPresentation.present(in: app)
                            }
                        } label: {
                            Image(systemName: app.canCaptureReceipt ? "doc.text.viewfinder" : "link")
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel(app.canCaptureReceipt ? Text("Add receipt") : Text("Pair iPhone"))
                        .disabled(app.receiptPairing.isBusy)
                    }
                }
                if app.canViewAlarm {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { alarmStore = app.makeAlarmStore() } label: {
                            Image(systemName: "shield.lefthalf.filled")
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel("Alarm")
                        .accessibilityIdentifier("home.alarm")
                    }
                }
                if app.calendarAPI != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { agendaStore = app.makeAgendaStore(calendar: calendar) } label: {
                            Image(systemName: "calendar")
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel("Calendar")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .tint(Theme.accent)
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView().appLanguage(app.appLanguage) }
            .receiptPairingSheet($pairingPresentation, app: app)
            .onChange(of: app.isPairingSheetUp) { _, up in
                if !up { openAlarmFromNotification(afterSheet: true) }
            }
            .receiptNewDeviceAlert(app: app, enabled: !showSettings && receiptFlow == nil && reviewStore == nil &&
                                   !pairingPresentation.isPresented(accessGeneration: app.receiptAccessGeneration))
            .sheet(isPresented: Binding(get: { agendaStore != nil }, set: { if !$0 { closeAgenda() } })) {
                if let agendaStore {
                    AgendaView(store: agendaStore, onClose: closeAgenda).appLanguage(app.appLanguage)
                }
            }
            .sheet(isPresented: Binding(get: { receiptFlow != nil }, set: { if !$0 { closeReceipt() } })) {
                if let receiptFlow { ReceiptScanView(flow: receiptFlow.flow).appLanguage(app.appLanguage) }
            }
            .sheet(isPresented: Binding(get: { budgetStore != nil }, set: { if !$0 { closeBudget() } })) {
                if let budgetStore {
                    BudgetView(store: budgetStore, onClose: closeBudget).appLanguage(app.appLanguage)
                }
            }
            .sheet(isPresented: Binding(get: { reviewStore != nil }, set: { if !$0 { closeReceiptReview() } })) {
                if let reviewStore {
                    ReceiptReviewView(store: reviewStore, onClose: closeReceiptReview).appLanguage(app.appLanguage)
                }
            }
            .sheet(isPresented: Binding(get: { alarmStore != nil }, set: { if !$0 { closeAlarm() } })) {
                if let alarmStore {
                    AlarmView(store: alarmStore, onClose: closeAlarm).appLanguage(app.appLanguage)
                }
            }
            .onChange(of: app.canViewAlarm) { _, allowed in
                if !allowed { closeAlarm() }
            }
            .onChange(of: alarmStore?.isCleared) { _, cleared in
                if cleared == true { closeAlarm() }
            }
            .onChange(of: app.alarmScreenRequestReady, initial: true) { _, ready in
                if ready { openAlarmFromNotification() }
            }
            .onChange(of: receiptFlow == nil) { _, idle in
                if idle, app.alarmScreenRequestReady { openAlarmFromNotification() }
            }
            .onChange(of: app.receiptReviewAPI == nil) { _, unavailable in
                if unavailable { closeReceiptReview() }
            }
            .onChange(of: reviewStore?.isCleared) { _, cleared in
                if cleared == true { closeReceiptReview() }
            }
            .onChange(of: app.budgetAPI == nil) { _, signedOut in
                if signedOut { closeBudget() }
            }
            .onChange(of: budgetStore?.isCleared) { _, cleared in
                if cleared == true { closeBudget() }
            }
            .onChange(of: app.calendarAPI == nil) { _, unavailable in
                if unavailable { closeAgenda() }
            }
            .onChange(of: agendaStore?.isDiscarded) { _, discarded in
                if discarded == true { closeAgenda() }
            }
            .onChange(of: app.phase) { _, phase in
                if phase != .ready {
                    closeBudget()
                    closeReceiptReview()
                    closeAgenda()
                    closeAlarm()
                }
            }
            .onDisappear {
                closeBudget()
                closeReceiptReview()
                closeAgenda()
                closeAlarm()
            }
            .onChange(of: app.receiptAccessGeneration) { _, generation in
                if receiptFlow?.accessGeneration != generation { closeReceipt() }
            }
            .refreshable { await app.refresh() }
            #if DEBUG
            .onAppear {
                // Screenshot automation: auto-present Settings for layout capture.
                if ProcessInfo.processInfo.arguments.contains("-vesta.openSettings") { showSettings = true }
            }
            #endif
        }
    }

    /// Sheet gone (Cancel, Done or swipe): drop any open draft server-side.
    private func closeReceipt() {
        guard let flow = receiptFlow?.flow else { return }
        receiptFlow = nil
        Task { await flow.abandon() }
    }

    private func closeBudget() {
        app.closeBudget()
        budgetStore?.clear()
        budgetStore = nil
    }

    private func closeReceiptReview() {
        app.closeReceiptReview()
        reviewStore = nil
    }

    private func closeAgenda() {
        app.closeAgenda()
        agendaStore = nil
    }

    private func closeAlarm() {
        app.closeAlarm()
        alarmStore = nil
    }

    /// Home's own sheets a notification tap never interrupts; `AppState.isPairingSheetUp` covers every pairing sheet.
    private var holdsAlarmRoute: Bool {
        receiptFlow != nil
            || pairingPresentation.isPresented(accessGeneration: app.receiptAccessGeneration)
    }

    /// A notification tap: dismiss other sheets (never a receipt or pairing in progress), then show the alarm screen.
    private func openAlarmFromNotification(afterSheet: Bool = false) {
        guard app.canOpenPendingAlarmScreen(isCovered: holdsAlarmRoute) else { return }
        let covered = afterSheet || showSettings || budgetStore != nil || reviewStore != nil || agendaStore != nil
        showSettings = false
        closeBudget()
        closeReceiptReview()
        closeAgenda()
        Task {
            // A sheet that is still dismissing would swallow the new presentation.
            if covered { try? await Task.sleep(for: .milliseconds(500)) }
            guard let store = app.takePendingAlarmScreen(isCovered: holdsAlarmRoute) else { return }
            alarmStore = store
        }
    }
}

// MARK: - Header

private struct GlobalsHeader: View {
    @Environment(AppState.self) private var app
    @Environment(\.locale) private var locale
    let globals: Globals

    var body: some View {
        // Tick once a minute so "N ago" keeps counting up and a reading crosses into
        // "stale" (red) even when nothing else refreshes the snapshot — a silent sensor
        // fires no event of its own. TimelineView pauses off-screen and while backgrounded,
        // so it's free when unseen (a coarse 60 s beat is plenty for a minute-grained badge).
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(alignment: .top, spacing: 20) {
                if let crib = app.formatTemp(globals.cribTemp) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(crib, systemImage: "thermometer.medium")
                            .accessibilityLabel("Crib")
                            .accessibilityValue(Text(verbatim: crib))
                        // Mains baby-monitor: no battery flag.
                        FreshnessBadge(ts: globals.cribTempTs, now: context.date)
                    }
                }
                if globals.hasOutdoorReading {
                    let outdoor = app.formatTemp(globals.outdoorTemp) ?? "—"
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Label(outdoor, systemImage: "cloud.sun")
                                .accessibilityLabel("Outdoor")
                                .accessibilityValue(Text(verbatim: outdoor))
                            if let hum = globals.outdoorHumidity {
                                Text(verbatim: BlindState.formatPercent(Int(hum), locale: locale))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                        // Local 433 feeder: temp + humidity share one battery.
                        FreshnessBadge(ts: globals.outdoorTempTs, batteryOk: globals.outdoorBatteryOk, now: context.date)
                    }
                }
                Spacer()
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.textPrimary)
        .vestaCard()
    }
}

// MARK: - Home overview

/// Discovery counters, Hestia's mode and the signed-in account.
private struct HomeOverviewCard: View {
    @Environment(AppState.self) private var app
    let overview: HomeOverview

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Home overview").font(.headline)
            Text("Devices: \(overview.devices)")
            Text("Confirmed: \(overview.confirmed)")
            Text("Unknown: \(overview.unknown)")
            if let mode = overview.mode {
                Text("Mode: \(mode)")
            }
            SignedInAccountRow(accountLabel: overview.accountLabel)
            // AppState keeps refreshes single-flight (shared with pull-to-refresh).
            Button("Refresh") { Task { await app.refresh() } }
                .buttonStyle(.bordered)
                .disabled(app.isRefreshing)
            .padding(.top, 4)
        }
        .font(.subheadline)
        .foregroundStyle(Theme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }
}

private struct SignedInAccountRow: View {
    let accountLabel: String?

    var body: some View {
        #if VESTA_UAT
        let shownAccount = accountLabel.map { _ in UATSeam.accountPlaceholder }
        #else
        let shownAccount = accountLabel
        #endif
        if let accountLabel = shownAccount {
            Text("Signed in as \(accountLabel)")
                .lineLimit(1)
                .privacySensitive()
        }
    }
}

/// The freshness / battery line under a globals sensor reading: a muted "N ago"
/// that turns red when the last sample is stale or the sensor's battery is low —
/// mirroring hestia's `freshnessMeta` badge. Renders nothing until the sensor has
/// sampled (and its battery is fine); the reading's absence already says "no data".
/// `now` is supplied by the parent's minute clock so the age (and the stale flip) stay live.
private struct FreshnessBadge: View {
    @Environment(\.locale) private var locale
    let ts: String?
    var batteryOk: Bool?
    let now: Date

    var body: some View {
        let meta = Freshness.evaluate(ts: ts, batteryOk: batteryOk, now: now)
        if meta.hasBadge {
            HStack(spacing: 5) {
                if let sampledAt = meta.sampledAt {
                    Text(sampledAt.formatted(
                        Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated).locale(locale)
                    ))
                }
                if meta.sampledAt != nil && meta.batteryLow {
                    Text(verbatim: "·")
                }
                if meta.batteryLow {
                    // Two views, not `Text + Text` (deprecated in iOS 26); the
                    // key stays "Low battery" so existing translations apply.
                    HStack(spacing: 0) {
                        Text(verbatim: "🪫 ")
                        Text("Low battery")
                    }
                }
            }
            .font(.caption2)
            .foregroundStyle(meta.warn ? Color.red : Theme.textSecondary)
        }
    }
}

// MARK: - Air conditioning

private struct KlimaCard: View {
    @Environment(AppState.self) private var app
    @Environment(\.locale) private var locale
    let klima: Components.Schemas.Klima
    let state: Components.Schemas.KlimaState?

    @State private var mode = ""
    @State private var temp = 0

    private var controls: KlimaControls { KlimaControls(klima) }
    private var programs: [String: [Int]] { controls.programs }
    private var modes: [String] { programs.keys.sorted() }
    private var temps: [Int] { (programs[mode] ?? []).sorted() }
    private var setpointControl: KlimaSetpointControl { KlimaSetpointControl(temps: temps) }
    private var target: Int? { KlimaSetpoints.setTarget(programs: programs, mode: mode, current: temp) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Air conditioning", systemImage: "wind").font(.headline)
                Spacer()
                Text(verbatim: pictogram)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityLabel("Air conditioning")
                    .accessibilityValue(Text(verbatim: accessibilityStatus))
            }
            Picker("Mode", selection: $mode) {
                ForEach(modes, id: \.self) { Text(modeLabel($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Temperature").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(verbatim: app.formatSetpoint(target ?? temp)).foregroundStyle(Theme.textPrimary)
            }
            KlimaSetpointPicker(control: setpointControl, celsius: $temp, format: app.formatSetpoint)
            HStack {
                Spacer()
                Button("Set") {
                    guard let target else { return }
                    Task { await app.klimaSet(mode: mode, temp: target) }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(target.flatMap { controls.setButton(mode: mode, temp: $0) } == nil)
                Button("Turn off") { Task { await app.klimaOff() } }
                    .buttonStyle(.bordered)
                    .disabled(!controls.canTurnOff)
            }
        }
        .disabled(app.isReadOnly)
        .vestaCard()
        .onAppear {
            if mode.isEmpty { mode = state?.mode ?? modes.first ?? "" }
            if temp == 0 { temp = state?.temp ?? temps.first ?? 22 }
        }
        .onChange(of: mode) { _, _ in
            if !temps.contains(temp), let first = temps.first { temp = first }
        }
        .onChange(of: temps) { _, _ in
            // A refresh can shrink the learned setpoints of the selected mode; keep `temp` valid.
            if let target, target != temp { temp = target }
        }
    }

    private var pictogram: String {
        guard let state, state.power else { return "⏻" }
        let icon = ["cool": "❄️", "heat": "🔥", "auto": "🔄", "dry": "💧", "fan": "🌀"][state.mode ?? ""] ?? "❄️"
        if let t = state.temp { return "\(icon) \(app.formatSetpoint(t))" }
        return icon
    }

    private var accessibilityStatus: String {
        let modeText = state?.mode.map { mode in
            var resource = modeLabel(mode)
            resource.locale = locale
            return String(localized: resource)
        }
        let tempText = state?.temp.map { app.formatSetpoint($0) }
        return KlimaControls.statusAccessibilityValue(
            power: state?.power == true,
            modeLabel: modeText,
            formattedTemp: tempText,
            onLabel: String(localized: "On", locale: locale),
            offLabel: String(localized: "Off", locale: locale)
        )
    }

    private func modeLabel(_ mode: String) -> LocalizedStringResource {
        switch mode {
        case "cool": "Cool"
        case "heat": "Heat"
        case "auto": "Auto"
        case "dry": "Dry"
        case "fan": "Fan"
        default: "\(mode)"
        }
    }
}

// MARK: - Whole home

private struct WholeHomeCard: View {
    @Environment(AppState.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Whole home").font(.headline)
            if app.hasLights {
                HStack {
                    Label("All lights", systemImage: "lightbulb.2").foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Turn on") { Task { await app.allLights(on: true) } }.buttonStyle(.bordered)
                    Button("Turn off") { Task { await app.allLights(on: false) } }.buttonStyle(.bordered)
                }
            }
            if app.hasBlinds {
                VStack(spacing: 8) {
                    HStack {
                        Label("All blinds", systemImage: "blinds.horizontal.closed").foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Raise") { Task { await app.allBlinds(up: true) } }.buttonStyle(.bordered)
                        Button("Lower") { Task { await app.allBlinds(up: false) } }.buttonStyle(.bordered)
                    }
                    AllBlindsSlider(initial: app.averageBlindPercent ?? 50)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(app.isReadOnly)
        .vestaCard()
    }
}

/// Whole-home blind position: one server scene sets every (non-excluded) blind.
/// The handle live-tracks the average reported position, mirroring the per-room row.
private struct AllBlindsSlider: View {
    @Environment(AppState.self) private var app
    @Environment(\.locale) private var locale
    @State private var percent: Double
    @State private var commands = SliderCommands()

    init(initial: Int) { _percent = State(initialValue: Double(initial)) }

    var body: some View {
        HStack(spacing: 10) {
            Slider(value: $percent, in: 0...100, step: 1) { editing in
                commands.isEditing = editing
                if !editing {
                    let command = commands.start(), value = Int(percent)
                    Task {
                        let refused = await app.setAllBlinds(percent: value)
                        let shouldSyncDeferred = commands.finish()
                        if refused, commands.mayReset(after: command) {
                            percent = Double(app.averageBlindPercent ?? 50)
                        } else if shouldSyncDeferred, let average = app.averageBlindPercent {
                            percent = Double(average)
                        }
                    }
                }
            }
            .tint(Theme.accent)
            .disabled(app.isReadOnly)
            Text(verbatim: readout)
                .font(.caption).foregroundStyle(Theme.textSecondary)
                .frame(minWidth: 34, alignment: .trailing)
        }
        .onChange(of: app.averageBlindPercent) { _, average in
            // Follow the reported average when idle, so a sweep or external move updates
            // the handle — but never fight an active drag or an in-flight send, or a
            // stray snapshot would yank the handle out from under the user (this mirrors
            // hestia's `busy || activeElement === slider` re-sync skip).
            guard let average, commands.shouldApplyExternalUpdate() else { return }
            percent = Double(average)
        }
    }

    // Show the live handle % while dragging; otherwise the reported average, or a dash
    // when no blind reports a position (never a fabricated "50 %").
    private var readout: String {
        if commands.isEditing || app.averageBlindPercent != nil {
            return BlindState.formatPercent(Int(percent), locale: locale)
        }
        return "—"
    }
}

// MARK: - Rooms

private struct RoomCard: View {
    @Environment(\.locale) private var locale
    let room: RoomGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: room.name(locale: locale)).font(.headline)
                .accessibilityIdentifier("home.roomName")
            ForEach(room.devices) { item in
                DeviceRow(item: item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vestaCard()
    }
}

private struct DeviceRow: View {
    @Environment(AppState.self) private var app
    let item: IdentifiedDevice

    private var highlighted: Bool { app.recentlyChanged.contains(item.id) }

    var body: some View {
        content
            .padding(8)
            .background(
                highlighted ? Theme.accent.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10)
            )
            .animation(.easeOut(duration: 0.6), value: highlighted)
    }

    @ViewBuilder private var content: some View {
        switch item.device._type {
        case "light", "plug": SwitchRow(item: item)
        case "blind": BlindRow(item: item)
        case "thermostat": ThermostatRow(item: item)
        default: SensorRow(item: item)
        }
    }
}

private struct SwitchRow: View {
    @Environment(AppState.self) private var app
    let item: IdentifiedDevice

    private var gangs: [Gangs.Gang] {
        Gangs.list(states: item.device.endpoints?.additionalProperties,
                   names: item.device.endpointNames?.additionalProperties)
    }

    var body: some View {
        if gangs.isEmpty {
            singleToggle
        } else {
            multiGang
        }
    }

    /// Plain single-gang switch: one toggle on the aggregate `switch`.
    private var singleToggle: some View {
        HStack {
            DeviceLabel(item: item)
            Spacer()
            Toggle("", isOn: Binding(
                get: { item.device._switch ?? false },
                set: { value in Task { await app.toggle(item, on: value) } }
            ))
            .labelsHidden()
            .tint(Theme.accent)
            .disabled(app.isReadOnly)
        }
    }

    /// Multi-gang switch: the device name once, then one toggle per channel.
    private var multiGang: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceLabel(item: item)
            ForEach(gangs) { gang in
                HStack {
                    gangLabel(gang).font(.subheadline).foregroundStyle(Theme.textSecondary)
                        .padding(.leading, 16)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { item.device.endpoints?.additionalProperties[String(gang.key)] ?? false },
                        set: { value in Task { await app.toggle(item, on: value, endpoint: gang.key) } }
                    ))
                    .labelsHidden()
                    .tint(Theme.accent)
                    .disabled(app.isReadOnly)
                }
            }
        }
    }

    private func gangLabel(_ gang: Gangs.Gang) -> Text {
        gang.name.isEmpty ? Text("Channel \(gang.key)") : Text(verbatim: gang.name)
    }
}

private struct BlindRow: View {
    @Environment(AppState.self) private var app
    @Environment(\.locale) private var locale
    let item: IdentifiedDevice
    @State private var percent: Double
    @State private var commands = SliderCommands()

    init(item: IdentifiedDevice) {
        self.item = item
        _percent = State(initialValue: Self.percent(item))
    }

    private static func percent(_ item: IdentifiedDevice) -> Double {
        item.device.level.map { Double(Control.coverPercent(value: $0)) } ?? 50
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                DeviceLabel(item: item)
                Spacer()
                Image(systemName: percent < 50 ? "blinds.horizontal.closed" : "blinds.horizontal.open")
                    .foregroundStyle(Theme.textSecondary)
                    .contentTransition(.symbolEffect(.replace))
                positionLabel.font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Slider(value: $percent, in: 0...100, step: 1) { editing in
                commands.isEditing = editing
                if !editing {
                    let command = commands.start(), value = Int(percent)
                    Task {
                        let refused = await app.setCover(item, percent: value)
                        let shouldSyncDeferred = commands.finish()
                        guard let current = app.allDevices.first(where: { $0.id == item.id }) else { return }
                        if refused, commands.mayReset(after: command) {
                            percent = Self.percent(current)
                        } else if shouldSyncDeferred, let level = current.device.level {
                            percent = Double(Control.coverPercent(value: level))
                        }
                    }
                }
            }
            .tint(Theme.accent)
            .disabled(app.isReadOnly)
        }
        .onChange(of: item.device.level) { _, newLevel in
            // Reflect external changes (e.g. "raise all") in the slider when idle.
            guard let newLevel, commands.shouldApplyExternalUpdate() else { return }
            percent = Double(Control.coverPercent(value: newLevel))
        }
    }

    private var positionLabel: Text {
        switch BlindState.from(percent: Int(percent)) {
        case .lowered: return Text("Lowered")
        case .raised: return Text("Raised")
        case .partial(let p): return Text(verbatim: BlindState.formatPercent(p, locale: locale))
        }
    }
}

private struct ThermostatRow: View {
    @Environment(AppState.self) private var app
    let item: IdentifiedDevice
    @State private var target: Int
    @State private var commands = SliderCommands()

    init(item: IdentifiedDevice) {
        self.item = item
        _target = State(initialValue: Self.target(item))
    }

    private static func target(_ item: IdentifiedDevice) -> Int {
        item.device.setpoint.map { Int($0.rounded()) } ?? 21
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                DeviceLabel(item: item, subtitle: statusLine)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { item.device.thermostatOn ?? false },
                    set: { value in Task { await app.setThermostatPower(item, on: value) } }
                ))
                .labelsHidden()
                .tint(Theme.accent)
                .disabled(app.isReadOnly)
            }
            HStack {
                Text("Target \(app.formatSetpoint(target))").font(.caption).foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            TemperatureSlider(celsius: $target, range: 4...28, onEditing: { commands.isEditing = $0 }) { value in
                let command = commands.start()
                Task {
                    let refused = await app.setThermostat(item, celsius: value)
                    let shouldSyncDeferred = commands.finish()
                    guard let current = app.allDevices.first(where: { $0.id == item.id }) else { return }
                    if refused, commands.mayReset(after: command) {
                        target = Self.target(current)
                    } else if shouldSyncDeferred, let setpoint = current.device.setpoint {
                        target = Int(setpoint.rounded())
                    }
                }
            }
            .disabled(app.isReadOnly)
        }
        .onChange(of: item.device.setpoint) { _, newSetpoint in
            // Reflect external changes (e.g. turning the thermostat off sets 4°) when idle.
            guard let setpoint = newSetpoint, commands.shouldApplyExternalUpdate() else { return }
            target = Int(setpoint.rounded())
        }
    }

    private var statusLine: String {
        let detected = app.formatTemp(item.device.temperature)
        let set = item.device.setpoint.map { app.formatSetpoint(Int($0.rounded())) }
        switch (detected, set) {
        case let (d?, s?): return "\(d) → \(s)"
        case let (d?, nil): return d
        case let (nil, s?): return "→ \(s)"
        default: return ""
        }
    }
}

private struct SensorRow: View {
    @Environment(AppState.self) private var app
    let item: IdentifiedDevice

    var body: some View {
        HStack {
            DeviceLabel(item: item)
            Spacer()
            stateText.font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    // Returns a Text (not a String) so localized labels honor the in-app
    // language override via the environment locale, not just the system language.
    private var stateText: Text {
        let device = item.device
        if let door = device.door {
            switch door {
            case "open": return Text("Open")
            case "closed": return Text("Closed")
            default: return Text(verbatim: door)
            }
        }
        if let motion = device.motion {
            return motion ? Text("Motion") : Text("No motion")
        }
        if let temp = app.formatTemp(device.temperature) { return Text(verbatim: temp) }
        return Text(verbatim: "—")
    }
}

/// Device name + a localized type/subtitle line, shared by every row.
private struct DeviceLabel: View {
    @Environment(\.locale) private var locale
    let item: IdentifiedDevice
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: item.displayName(locale: locale)).foregroundStyle(Theme.textPrimary)
            Group {
                if let subtitle { Text(verbatim: subtitle) }
                else { Text(typeLabel(item.device._type)) }
            }
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
        }
    }

    private func typeLabel(_ type: String) -> LocalizedStringResource {
        switch type {
        case "light": "Light"
        case "blind": "Blinds"
        case "thermostat": "Thermostat"
        case "plug": "Socket"
        case "motion": "Motion sensor"
        case "door": "Door"
        case "water": "Leak sensor"
        case "smoke": "Smoke sensor"
        default: "Unknown"
        }
    }
}
