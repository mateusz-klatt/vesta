import SwiftUI

/// The presence devices a manager can list and remove.
struct AlarmDevicesView: View {
    @Environment(\.dismiss) private var dismiss
    let store: AlarmDevicesStore
    @Environment(\.locale) private var locale

    var body: some View {
        List {
            if store.armedByRemoval {
                Label {
                    Text("The alarm is now armed.")
                } icon: {
                    Image(systemName: "lock.shield.fill").foregroundStyle(Theme.accent)
                }
                    .accessibilityIdentifier("alarm.devices.armed")
            }
            if store.canManage, let devices = store.devices {
                if devices.isEmpty {
                    Text("No devices report presence yet.").foregroundStyle(Theme.textSecondary)
                }
                ForEach(devices) { device in row(device) }
            } else if store.canRetryInitialLoad {
                Section {
                    Button("Try again") { Task { await store.load() } }
                        .buttonStyle(.bordered)
                }
            }
        }
        .overlay {
            if store.devices == nil, store.isLoading { ProgressView() }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let failure = store.notice { AlarmNotice(message: failure.message) }
        }
        .navigationTitle("Presence devices")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
        .task(id: ObjectIdentifier(store)) { await store.reload() }
        .onChange(of: store.hasManagementAccess, initial: true) { _, allowed in
            if !allowed { dismiss() }
        }
        .onDisappear { store.screenClosed() }
        .alert(
            Text("Remove this device?"),
            isPresented: Binding(get: { store.isConfirmingRemoval },
                                 set: { if !$0 { store.cancelRemoval() } }),
            presenting: store.pendingRemoval
        ) { device in
            Button("Remove", role: .destructive) { store.confirmRemoval(device) }
            Button("Cancel", role: .cancel) { store.cancelRemoval() }
        } message: { device in
            Text(verbatim: AlarmPresentation.removalMessage(device, locale: locale))
        }
    }

    private func row(_ device: AlarmDeviceWire) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: device.deviceName)
                    if device.silent {
                        Text("Silent")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.textSecondary.opacity(0.2), in: Capsule())
                    }
                }
                Group {
                    Text(verbatim: AlarmPresentation.deviceOwner(device))
                    Text(AlarmPresentation.deviceState(device.state))
                    if let seen = device.lastSeenDate {
                        Text("Last seen \(seen, format: .dateTime.day().month().hour().minute())")
                    }
                    if let end = device.pairingEndDate {
                        Text("Pairing valid until \(end, format: .dateTime.day().month().year())")
                    }
                }
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
                if device.needsNewPairing {
                    Text("Unpair and pair again").font(.footnote).foregroundStyle(Theme.accentText)
                }
            }
            Spacer()
            Button("Remove", role: .destructive) { store.requestRemoval(device) }
                .buttonStyle(.bordered)
                .disabled(store.removing != nil)
        }
    }
}
