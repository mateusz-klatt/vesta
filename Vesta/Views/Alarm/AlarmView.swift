import SwiftUI

/// The away-alarm screen: hestia's status, the mode (with alarm.control), and the event list.
struct AlarmView: View {
    let store: AlarmStore
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if let status = store.status {
                    statusSection(status)
                    modeSection(status)
                    if !status.members.isEmpty { membersSection(status) }
                    if !status.uncountedInAuto.isEmpty { uncountedSection(status) }
                } else if store.canRetryInitialLoad {
                    Section {
                        Button("Try again") { Task { await store.load() } }
                            .buttonStyle(.bordered)
                    }
                }
                if store.showsPresenceDevices { devicesSection }
                if store.status != nil { eventsSection }
            }
            .overlay {
                if store.status == nil, store.isLoading { ProgressView() }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            // Above the list, not in it: a refused tap on an event further down must be seen.
            .safeAreaInset(edge: .top, spacing: 0) {
                if let notice = store.ackAllNotice { AlarmNotice(message: notice.message) }
                else if let failure = store.failure { AlarmNotice(message: failure.message) }
            }
            .navigationTitle("Alarm")
            .navigationDestination(for: Destination.self) { _ in
                if let devices = store.devices { AlarmDevicesView(store: devices) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done", action: onClose) }
            }
            .refreshable { await store.load() }
            .task(id: ObjectIdentifier(store)) {
                await store.load()
                await store.refreshWhileVisible()
            }
            .alert(
                confirmationTitle,
                isPresented: Binding(get: { store.isConfirming },
                                     set: { if !$0 { store.cancelPendingMode() } }),
                presenting: store.pendingConfirmation
            ) { mode in
                if mode == .armed {
                    Button("Arm") { store.confirmMode(mode) }
                } else {
                    Button("Disarm", role: .destructive) { store.confirmMode(mode) }
                }
                Button("Cancel", role: .cancel) { store.cancelPendingMode() }
            }
            .alert(
                store.pendingLeaveOut.map { Text(AlarmPresentation.leaveOutTitle($0)) } ?? Text("Leave out"),
                isPresented: Binding(get: { store.isConfirmingLeaveOut },
                                     set: { if !$0 { store.cancelLeaveOut() } }),
                presenting: store.pendingLeaveOut
            ) { choice in
                Button(choice.leftOut ? "Leave out" : "Don’t leave out") { store.confirmLeaveOut(choice) }
                Button("Cancel", role: .cancel) { store.cancelLeaveOut() }
            } message: { choice in
                Text(AlarmPresentation.leaveOutMessage(choice))
            }
            .alert("Acknowledge all",
                   isPresented: Binding(get: { store.isConfirmingAckAll },
                                        set: { if !$0 { store.cancelAcknowledgeAll() } }),
                   presenting: store.pendingAckAll) { confirmation in
                Button("Acknowledge all") { store.confirmAcknowledgeAll(confirmation) }
                Button("Cancel", role: .cancel) { store.cancelAcknowledgeAll() }
            } message: { _ in
                Text("Acknowledge all fired events up to now, including older events that aren’t shown?")
            }
        }
    }

    private var confirmationTitle: Text {
        store.pendingConfirmation == .armed ? Text("Arm the alarm?") : Text("Disarm the alarm?")
    }

    private func statusSection(_ status: AlarmStatusWire) -> some View {
        Section {
            Label {
                Text(status.effectiveArmed ? "The alarm is armed" : "The alarm is not armed")
            } icon: {
                Image(systemName: status.effectiveArmed ? "lock.shield.fill" : "shield.slash")
                    .foregroundStyle(Theme.accent)
            }
            .accessibilityIdentifier("alarm.armed")
            Text(AlarmPresentation.household(status.household))
                .foregroundStyle(Theme.textSecondary)
            if let reason = status.idleReason {
                Text(AlarmPresentation.idle(reason))
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("alarm.idle")
            }
        }
    }

    private func modeSection(_ status: AlarmStatusWire) -> some View {
        Section("Mode") {
            Picker("Mode", selection: Binding(
                get: { AlarmSettableMode(rawValue: status.mode.rawValue) },
                set: { if let mode = $0 { store.requestMode(mode) } }
            )) {
                ForEach(AlarmSettableMode.allCases, id: \.self) { mode in
                    Text(AlarmPresentation.mode(mode.mode)).tag(Optional(mode))
                }
            }
            .pickerStyle(.segmented)
            .disabled(!store.canControl || store.changingMode != nil)
            .accessibilityIdentifier("alarm.mode")
            if status.mode == .unknown {
                Text(AlarmPresentation.mode(.unknown)).foregroundStyle(Theme.textSecondary)
            }
            if !store.canControl {
                Text("You can view the alarm but not change it.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func membersSection(_ status: AlarmStatusWire) -> some View {
        Section("Household") {
            ForEach(status.members, id: \.username) { member in
                LabeledContent {
                    Text(AlarmPresentation.presence(member.presence))
                } label: {
                    Text(verbatim: member.username)
                }
            }
        }
    }

    /// The sentences are long, so the button stands below them.
    private func uncountedSection(_ status: AlarmStatusWire) -> some View {
        Section {
            ForEach(status.uncountedInAuto, id: \.username) { member in
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: member.username)
                        Text(AlarmPresentation.uncounted(member.status, nobodyCounted: status.isNobodyCounted))
                            .font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                    if let choice = store.leaveOutChoice(for: member) {
                        Button(choice.leftOut ? "Leave out" : "Don’t leave out") { store.requestLeaveOut(choice) }
                            .buttonStyle(.bordered)
                            .disabled(store.changingMember != nil)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("alarm.uncounted")
            }
        } header: {
            Text("Not counted in automatic mode")
        } footer: {
            // Choosing Automatic while it is on ends no hold, so say what does.
            if status.canStartAfresh {
                Text("To start afresh, switch to Disarmed and back to Automatic. Automatic mode then waits until these people are counted again or left out.")
            }
        }
    }

    private enum Destination: Hashable { case devices }

    private var devicesSection: some View {
        Section {
            NavigationLink(value: Destination.devices) { Text("Presence devices") }
            .accessibilityIdentifier("alarm.devices")
        }
    }

    private var eventsSection: some View {
        Section("Events") {
            if store.canAcknowledgeAll {
                Button("Acknowledge all") { store.requestAcknowledgeAll() }
                    .disabled(!store.canStartAckAll)
                    .accessibilityIdentifier("alarm.acknowledgeAll")
            }
            if store.events.isEmpty, store.status != nil {
                Text("No alarm events").foregroundStyle(Theme.textSecondary)
            }
            ForEach(store.events) { event in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AlarmPresentation.kind(event.kind))
                        HStack(spacing: 4) {
                            Text(AlarmPresentation.state(event.state))
                            Text(verbatim: "·")
                            Text(event.occurredDate, format: .dateTime.day().month().hour().minute())
                        }
                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    if event.isAcknowledged {
                        Text("Acknowledged").font(.footnote).foregroundStyle(Theme.textSecondary)
                    } else if store.canControl, event.canAcknowledge {
                        Button("Acknowledge") { Task { await store.acknowledge(event) } }
                            .buttonStyle(.bordered)
                            .disabled(store.isAcknowledgingAll || store.acknowledging.contains(event.id))
                    }
                }
            }
            if store.hasMoreEvents {
                Button("Load more") { Task { await store.loadMore() } }
                    .disabled(store.isLoadingMore)
            }
        }
    }
}

/// What went wrong, kept in view above a scrolling list.
struct AlarmNotice: View {
    @Environment(\.locale) private var locale
    let message: LocalizedStringResource

    private var text: String {
        var message = message
        message.locale = locale
        return String(localized: message)
    }

    var body: some View {
        Label { Text(message) } icon: { Image(systemName: "exclamationmark.circle") }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
            .accessibilityIdentifier("alarm.notice")
            // It can appear far from the button that caused it. VoiceOver reads it without moving its focus.
            .onChange(of: text, initial: true) { _, text in
                AccessibilityNotification.Announcement(text).post()
            }
    }
}
