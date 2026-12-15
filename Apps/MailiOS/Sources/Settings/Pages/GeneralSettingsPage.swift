import MailActions
import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

struct GeneralSettingsPage: View {
    let phone: PhoneMail
    @State private var model: GeneralSettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: GeneralSettingsModel(environment: phone.environment))
    }

    static let snoozeNote = "Snoozed threads wake on your other devices too, because a snooze is a label in Gmail. "
        + "Turning this off pauses waking on this iPhone only."
    static let sendLaterNote = "Scheduled messages wait as drafts in Gmail and go out from the first device running "
        + "Mail after their time. Turning this off stops this iPhone sending them."
    static let remindersNote = "Reminders stay on this iPhone only."

    private var modules: [FeatureModuleID] { phone.environment.modules.modules }
    private var canEdit: Bool { model.availability.canEditSettings }

    var body: some View {
        let writing = Bindable(phone.environment.composeText)
        Form {
            Section("Sending") {
                Picker("Undo send", selection: binding(model.undoSend)) {
                    ForEach(GeneralSettingsModel.undoSendChoices, id: \.self) {
                        Text(GeneralSettingsModel.undoSendTitle($0)).tag($0)
                    }
                }
                .accessibilityIdentifier("settings.general.undoSend")
                switchRow("Mark done after sending a reply", model.sendAndMarkDone,
                          note: "A sent reply or forward marks its conversation done and returns to the list.")
                switchRow("Signature on replies and forwards", model.signatureOnReplies,
                          note: GeneralSettingsModel.signatureOnRepliesNote)
                if model.showsConfirmBeforeSending {
                    switchRow(GeneralSettingsModel.confirmBeforeSendingTitle, model.confirmEverySend,
                              note: GeneralSettingsModel.confirmEverySendNote)
                }
            }
            .disabled(!canEdit)
            Section {
                Picker("Autocorrect", selection: writing.autocorrect) {
                    ForEach(AutocorrectChoice.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                }
                Toggle("Check spelling while typing", isOn: writing.continuousSpelling)
                Toggle("Automatic lists", isOn: writing.autoLists)
                Picker("Pasted image size", selection: writing.pastedImageSize) {
                    ForEach(InlineImageSize.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Writing")
            } footer: {
                Text(ComposeTextSettings.protectedNote)
            }
            Section("Swipes") { SwipeActionPickers() }
            Section("Inbox") {
                Picker("Tab counts", selection: binding(model.tabCounts)) {
                    ForEach(TabCountMode.allCases, id: \.self) { Text(GeneralSettingsModel.tabCountTitle($0)).tag($0) }
                }
                Picker("Account counts", selection: binding(model.accountCounts)) {
                    ForEach(AccountCountMode.allCases, id: \.self) {
                        Text(GeneralSettingsModel.accountCountTitle($0)).tag($0)
                    }
                }
                switchRow("Show sync progress", model.showPendingSync,
                          note: "How many changes are still on their way to Gmail.")
                switchRow("Show splits in Move to", model.moveToSuperset,
                          note: "Move to also lists Inbox, Important, Other and your splits above the labels.")
            }
            .disabled(!canEdit)
            if modules.contains(.snooze) || modules.contains(.sendLater) || modules.contains(.reminders) {
                Section {
                    if modules.contains(.snooze) {
                        switchRow("Snoozing", model.snooze, note: Self.snoozeNote)
                        switchRow("Mark unread when snoozed mail returns", model.snoozeMarkUnread)
                    }
                    if modules.contains(.sendLater) {
                        switchRow("Send later", model.sendLater, note: Self.sendLaterNote)
                    }
                    if modules.contains(.reminders) {
                        switchRow("Reminders", model.reminders, note: Self.remindersNote)
                    }
                } header: {
                    Text("On this iPhone")
                }
                .disabled(!canEdit)
            }
            if modules.contains(.snooze) || modules.contains(.reminders) {
                Section {
                    Picker("Default time", selection: binding(model.defaultReminderTime)) {
                        ForEach(model.defaultReminderTimeChoices, id: \.self) {
                            Text(GeneralSettingsModel.defaultReminderTimeTitle($0)).tag($0)
                        }
                    }
                    switchRow("Weekdays only", model.reminderWeekdaysOnly, note: GeneralSettingsModel.reminderWeekdaysOnlyNote)
                } header: {
                    Text("Reminders and snooze")
                } footer: {
                    Text(GeneralSettingsModel.defaultReminderTimeNote)
                }
                .disabled(!canEdit)
            }
            Section {
                Button("Welcome tour") { phone.present(.welcomeTour) }
                Button("Send feedback") { phone.present(.feedback) }
            }
            if let message = model.errorMessage {
                Section { Text(message).foregroundStyle(theme.textDanger) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("General")
        .navigationBarTitleDisplayMode(.inline)
        .task { model.start() }
    }

    static func title(_ choice: AutocorrectChoice) -> String {
        switch choice {
        case .system: "Same as iOS"
        case .on: "On"
        case .off: "Off"
        }
    }

    private func binding<Value>(_ setting: StoredSetting<Value>) -> Binding<Value> {
        Binding(get: { setting.value }, set: { value in Task { await setting.set(value) } })
    }

    @ViewBuilder
    private func switchRow(_ title: String, _ setting: StoredSetting<Bool>, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(title, isOn: binding(setting))
            if let note {
                Text(note).font(.footnote).foregroundStyle(theme.textSecondary)
            }
        }
    }
}
