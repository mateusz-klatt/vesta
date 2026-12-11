import SwiftUI

/// Presence devices: the devices enrolled for the away alarm, and removing one (with alarm.control).
struct AlarmDevicesView: View {
    let store: AlarmDevicesStore

    var body: some View {
        List {
            if store.armedByRemoval {
                Label { Text("The alarm is now armed.") } icon: { Image(systemName: "lock.shield.fill") }
                    .accessibilityIdentifier("alarm.devices.armed")
            }
            if let failure = store.failure {
                Label { Text(failure.message) } icon: { Image(systemName: "exclamationmark.circle") }
                    .foregroundStyle(Theme.textSecondary)
            }
            if store.canManage, let devices = store.devices {
                if devices.isEmpty {
                    Text("No devices report presence yet.").foregroundStyle(Theme.textSecondary)
                }
                ForEach(devices) { device in row(device) }
            }
        }
        .overlay {
            if store.devices == nil, store.isLoading { ProgressView() }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Presence devices")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
        .task(id: ObjectIdentifier(store)) { await store.reload() }
        .onDisappear { store.screenClosed() }
        .confirmationDialog(
            Text("Remove this device?"),
            isPresented: Binding(get: { store.pendingRemoval != nil },
                                 set: { if !$0 { store.cancelRemoval() } }),
            titleVisibility: .visible,
            presenting: store.pendingRemoval
        ) { device in
            Button("Remove", role: .destructive) { store.confirmRemoval(device) }
            Button("Cancel", role: .cancel) { store.cancelRemoval() }
        } message: { _ in
            Text("In automatic mode, the alarm may arm right away. To report presence again, reporting must be turned on again on the device.")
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
                    HStack(spacing: 4) {
                        Text(AlarmPresentation.deviceState(device.state))
                        if let seen = device.lastSeenDate {
                            Text(verbatim: "·")
                            Text("Last seen \(seen, format: .dateTime.day().month().hour().minute())")
                        }
                    }
                }
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button("Remove", role: .destructive) { store.requestRemoval(device) }
                .buttonStyle(.bordered)
                .disabled(store.removing != nil)
        }
    }
}
