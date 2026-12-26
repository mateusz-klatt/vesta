import SwiftUI

/// Minimal settings: change the server, pick units + language, sign out.
struct SettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var urlText = ""
    @State private var urlInvalid = false
    @State private var pairingPresentation = ReceiptPairingPresentation()
    @State private var pairingMessage: LocalizedStringResource?
    @State private var unpairConfirmation = UnpairConfirmation()

    /// Languages Vesta ships (matches the String Catalog).
    static let languages = [
        "ar", "bn", "bs", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fil",
        "fr", "ga", "he", "hi", "hr", "hu", "hy", "id", "is", "it", "ja", "ko",
        "lt", "lv", "ms", "my", "nb", "nl", "pl", "pt-BR", "ro", "ru", "sk", "sq",
        "sr-Latn", "sv", "sw", "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant",
    ]

    var body: some View {
        @Bindable var app = app
        NavigationStack {
            Form {
                Section("Server") {
                    LabeledContent("Address") {
                        Text(verbatim: app.backendURLString).foregroundStyle(Theme.textSecondary)
                    }
                    TextField("https://hestia.example", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                    if urlInvalid {
                        Text("Enter just the origin, e.g. https://hestia.example (no path).")
                            .font(.footnote).foregroundStyle(.red)
                    }
                    if let error = app.sessionStorageError {
                        Text(error.message).font(.footnote).foregroundStyle(.red)
                    }
                    Button("Save & connect") {
                        if app.saveAndConnect(urlText) { dismiss() } else { urlInvalid = app.sessionStorageError == nil }
                    }
                    .disabled(urlText.isEmpty)
                }

                Section("Display") {
                    Picker("Temperature", selection: $app.tempScale) {
                        Text("Celsius (°C)").tag(TempScale.celsius)
                        Text("Fahrenheit (°F)").tag(TempScale.fahrenheit)
                    }
                    Picker("Language", selection: $app.appLanguage) {
                        // Single Text (not an HStack) so the menu picker's collapsed
                        // value renders it; interpolating Text keeps "System" localized.
                        Text("🌐  \(Text("System"))").tag(String?.none)
                        ForEach(Self.languages, id: \.self) { code in
                            Text(verbatim: "\(Lang.flag(code))  \(Lang.autonym(code))").tag(String?.some(code))
                        }
                    }
                }

                if app.showsDevicePairingSettings {
                    Section {
                        if app.hasBoundDeviceForSettings {
                            Text("Paired")
                            if app.offersRotatingDevicePair {
                                Button("Pair again") { pairingPresentation.present(in: app) }
                            }
                            Button("Unpair phone", role: .destructive) {
                                unpairConfirmation.request(
                                    accessGeneration: app.receiptAccessGeneration,
                                    isPaired: app.hasBoundDeviceForSettings,
                                    isBusy: app.receiptPairing.isBusy
                                )
                            }
                        } else if app.receiptPairingAction != .signIn {
                            Text("Not paired")
                            if app.receiptPairingAction == .updateServer {
                                Text(AppState.updateServerToPairNotice).foregroundStyle(Theme.textSecondary)
                            } else {
                                Button {
                                    pairingPresentation.present(in: app)
                                } label: {
                                    if app.receiptPairing.status == .pairAgain { Text("Pair again") }
                                    else { Text("Pair iPhone") }
                                }
                            }
                        }
                        if let notice = pairingMessage ?? app.receiptPairing.pairingNotice {
                            Text(notice).foregroundStyle(Theme.textSecondary)
                        }
                        if let notice = app.receiptPairing.revocationNotice {
                            Text(notice).foregroundStyle(Theme.textSecondary)
                        }
                        if app.receiptPairingAction == .signIn {
                            Button("Sign in") { if app.signInAgainForDeviceExchange() { dismiss() } }
                        }
                        ReceiptDeviceLimitDetails(limit: app.receiptPairing.deviceLimit)
                    } header: {
                        Text(pairingSectionTitle)
                    }
                    .disabled(app.receiptPairing.isBusy)
                    .overlay {
                        if app.receiptPairing.isBusy { ProgressView() }
                    }
                }

                if app.showsAwayAlarmSettings {
                    Section {
                        if app.showsPresenceSettings {
                            Toggle("Report when I’m away", isOn: Binding(
                                get: { app.presence.isEnabled }, set: { app.setPresenceEnabled($0) }
                            ))
                            .tint(Theme.accent)
                            if app.presence.isEnabled {
                                if app.presence.hasHome { Text("Home is set") }
                                Button("Set home here") { Task { await app.setPresenceHome() } }
                                    .disabled(app.presence.isSettingHome)
                                if let notice = app.presenceOptInNotice, !app.receiptPairing.isBusy {
                                    Text(notice).foregroundStyle(Theme.textSecondary)
                                }
                                if let notice = app.presence.notice {
                                    Text(notice.message).foregroundStyle(Theme.textSecondary)
                                    if notice.offersOpenSettings {
                                        Button("Open Settings") {
                                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                                        }
                                    }
                                }
                            }
                        }
                        if app.showsAlarmPushSettings {
                            Toggle("Alarm notifications", isOn: Binding(
                                get: { app.alarmPush.isEnabled },
                                set: { enabled in Task { await app.setAlarmPushEnabled(enabled) } }
                            ))
                            .tint(Theme.accent)
                            .disabled(app.alarmPush.isBusy)
                            if let notice = app.alarmPush.notice {
                                Text(notice.message).foregroundStyle(Theme.textSecondary)
                                if notice.offersOpenSettings {
                                    Button("Open Settings") {
                                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("Away alarm")
                    } footer: {
                        if app.showsPresenceSettings {
                            Text("Your home location stays on this iPhone. Vesta only tells hestia whether you’re home or away.")
                        }
                    }
                }

                Section {
                    Button(app.signOutButtonTitle, role: .destructive) {
                        Task { if await app.signOut() { dismiss() } }
                    }
                    if let error = app.sessionStorageError { Text(error.message).foregroundStyle(Theme.textSecondary) }
                }
            }
            .navigationTitle("Settings")
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .onAppear {
                urlText = app.backendURLString
                app.receiptPairing.refreshStatus()
            }
            .alert(
                Text(pairingSectionTitle),
                isPresented: Binding(
                    get: { unpairRequest != nil },
                    set: { if !$0 { unpairConfirmation.dismiss() } }
                ),
                presenting: unpairRequest
            ) { request in
                Button("Unpair phone", role: .destructive) { unpair(request) }
                    .disabled(app.receiptPairing.isBusy)
                Button("Cancel", role: .cancel) { unpairConfirmation.dismiss() }
            } message: { _ in
                if let message = UnpairConfirmation.message(includesBudget: app.budgetAPI != nil) { Text(message) }
            }
            .receiptPairingSheet($pairingPresentation, app: app)
            .receiptNewDeviceAlert(app: app, enabled: !pairingPresentation.isPresented(accessGeneration: app.receiptAccessGeneration))
        }
    }

    private var pairingSectionTitle: LocalizedStringResource {
        app.receiptsAPI == nil ? "Budget" : "Receipts"
    }

    private var unpairRequest: UnpairConfirmation.Request? {
        unpairConfirmation.presented(
            accessGeneration: app.receiptAccessGeneration, isPaired: app.hasBoundDeviceForSettings
        )
    }

    private func unpair(_ request: UnpairConfirmation.Request) {
        guard unpairConfirmation.confirm(
            request, accessGeneration: app.receiptAccessGeneration,
            isPaired: app.hasBoundDeviceForSettings, isBusy: app.receiptPairing.isBusy
        ) else { return }
        pairingMessage = nil
        // Pin the credential and generation now: the task below starts after a hop, and an exchange or
        // scope change in that gap must not get its new credential revoked.
        let target: AppState.ReceiptUnpairTarget?
        do {
            target = try app.receiptUnpairTarget()
        } catch {
            pairingMessage = DevicePairingError.storage.message
            return
        }
        guard let target else { return }
        Task {
            do {
                try await app.unpairReceipts(target)
            } catch {
                pairingMessage = DevicePairingError.storage.message
            }
        }
    }
}
