import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI
import UIKit

/// Settings over the same keys the Mac uses (`NotificationsSettingsModel`); delivery is separate.
struct NotificationsSettingsPage: View {
    let phone: PhoneMail
    @State private var model: NotificationsSettingsModel
    @Environment(\.touch) private var theme
    @Environment(\.openURL) private var openURL

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: NotificationsSettingsModel(environment: phone.environment))
    }

    var body: some View {
        Form {
            switch model.authorization {
            case .denied:
                Section {
                    Label("Notifications are off for Mail in iOS Settings.", systemImage: "bell.slash")
                        .foregroundStyle(theme.textWarning)
                    Button("Open iOS Settings") { openSystemSettings() }
                }
            case .notDetermined:
                Section {
                    Button("Allow notifications") { Task { await allow() } }
                }
            case .authorized:
                EmptyView()
            }
            Section {
                ForEach(model.accounts) { row in
                    Picker(row.title, selection: Binding(
                        get: { row.mode },
                        set: { mode in Task { await model.setNewMailMode(mode, for: row.id) } })) {
                        ForEach(NewMailNotifications.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
            } header: {
                Text("New mail")
            } footer: {
                Text(NotificationsSettingsModel.newMailNote)
            }
            Section("Also notify me") {
                Toggle("Snoozed conversations come back", isOn: Binding(
                    get: { model.preferences.snoozeReturned }, set: { on in Task { await model.setSnoozeReturned(on) } }))
                Toggle("Reminders", isOn: Binding(get: { model.remindersOn }, set: { on in Task { await model.setReminders(on) } }))
            }
            Section {
                Toggle("Show previews", isOn: Binding(get: { !model.preferences.hidePreviews },
                                                      set: { model.setShowPreviews($0) }))
            } header: {
                Text("Previews")
            } footer: {
                Text("Off shows the sender only.")
            }
            Section {
                Button("Send test notification") { Task { await model.sendTest() } }
            } footer: {
                if model.testSent { Text("Sent.") }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task { model.start() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            Task { await model.refreshAuthorization() }
        }
    }

    private func allow() async {
        _ = await phone.environment.system.notifications?.requestPermissionIfNeeded()
        await model.refreshAuthorization()
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
    }
}
