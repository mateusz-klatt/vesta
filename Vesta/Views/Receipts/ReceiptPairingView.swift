import SwiftUI

@MainActor
struct ReceiptPairingPresentation {
    /// Holds a notification tap in `AppState` from the request until the sheet has dismissed.
    let id = UUID()
    private var presentedAt: Int?

    mutating func present(in app: AppState) {
        guard app.showsDevicePairingSettings else { return }
        presentedAt = app.receiptAccessGeneration
        app.pairingSheetRequested(id)
    }

    func isPresented(accessGeneration: Int) -> Bool {
        presentedAt == accessGeneration
    }

    mutating func dismiss(accessGeneration: Int) {
        if isPresented(accessGeneration: accessGeneration) { presentedAt = nil }
    }
}

extension View {
    func receiptPairingSheet(_ presentation: Binding<ReceiptPairingPresentation>, app: AppState) -> some View {
        let generation = app.receiptAccessGeneration
        let isPresented = Binding(
            get: { presentation.wrappedValue.isPresented(accessGeneration: generation) },
            set: { if !$0 { presentation.wrappedValue.dismiss(accessGeneration: generation) } }
        )
        let id = presentation.wrappedValue.id
        return sheet(isPresented: isPresented, onDismiss: { app.pairingSheetDismissed(id) }) {
            ReceiptPairingView().appLanguage(app.appLanguage)
                .onAppear { app.pairingSheetShown(id) }
        }
        // A presenter that goes away takes its sheet along, and may skip the sheet's `onDismiss`.
        .onDisappear { app.pairingSheetDismissed(id) }
    }

    func receiptNewDeviceAlert(app: AppState, enabled: Bool) -> some View {
        alert("This iPhone was paired as a new device.", isPresented: Binding(
            get: { enabled && app.receiptPairing.showNewDeviceAlert },
            set: { if !$0 { app.receiptPairing.dismissNewDeviceAlert() } }
        )) {
            Button("OK", role: .cancel) {}
        }
    }
}

struct ReceiptPairingView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var message: LocalizedStringResource?

    var body: some View {
        NavigationStack {
            Form {
                if let message = message ?? app.receiptPairing.pairingNotice {
                    Text(message).foregroundStyle(Theme.textSecondary)
                }
                ReceiptDeviceLimitDetails(limit: app.receiptPairing.deviceLimit)
                Section {
                    switch app.receiptPairingAction {
                    case .pair:
                        Button { submit() } label: {
                            if app.receiptPairing.status == .notPaired { Text("Pair iPhone") }
                            else { Text("Pair again") }
                        }
                    case .signIn:
                        Button("Sign in") { if app.signInAgainForDeviceExchange() { dismiss() } }
                    case .updateServer:
                        Text(AppState.updateServerToPairNotice).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .disabled(app.receiptPairing.isBusy)
            .overlay {
                if app.receiptPairing.isBusy { ProgressView() }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(app.receiptPairing.status == .notPaired ? Text("Pair iPhone") : Text("Pair again"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(app.receiptPairing.isBusy)
                }
            }
        }
        .interactiveDismissDisabled(app.receiptPairing.isBusy)
    }

    private func submit() {
        message = nil
        Task {
            do {
                if try await app.pairReceiptsByExchange() { dismiss() }
            } catch is CancellationError {
                dismiss()
            } catch let error as DevicePairingError {
                message = app.receiptPairing.pairingNotice ?? error.message
            } catch {
                message = app.receiptPairing.pairingNotice ?? APIError.cannotConnect.message
            }
        }
    }
}

struct ReceiptDeviceLimitDetails: View {
    let limit: DeviceExchangeLimit?

    var body: some View {
        if let limit {
            VStack(alignment: .leading) {
                Text(verbatim: limit.deviceName)
                if let tokenID = limit.tokenID {
                    Text(verbatim: tokenID).font(.caption.monospaced())
                }
            }
            .foregroundStyle(Theme.textSecondary)
            .textSelection(.enabled)
            .privacySensitive()
        }
    }
}
