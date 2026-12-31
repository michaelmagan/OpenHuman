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

    static let sendLaterNote = "Scheduled messages wait as drafts in Gmail and go out from the first device running "
        + "Mail after their time. Turning this off stops this iPhone sending them."
    static let remindMeNote = "Swipe a conversation or tap the bell to set one. It leaves the Inbox until then. "
        + "Reminders are Gmail labels, so they come back on your other devices too."

    private var modules: [FeatureModuleID] { phone.environment.modules.modules }
    private var canEdit: Bool { model.availability.canEditSettings }

    var body: some View {
        let writing = Bindable(phone.environment.composeText)
        ScrollViewReader { proxy in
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
                if modules.contains(.sendLater) {
                    Section {
                        switchRow("Send later", model.sendLater, note: Self.sendLaterNote)
                    } header: {
                        Text("On this iPhone")
                    }
                    .disabled(!canEdit)
                }
                if modules.contains(.reminders) {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Default time", selection: binding(model.defaultReminderTime)) {
                                ForEach(model.defaultReminderTimeChoices, id: \.self) {
                                    Text(GeneralSettingsModel.defaultReminderTimeTitle($0)).tag($0)
                                }
                            }
                            Text(GeneralSettingsModel.defaultReminderTimeNote).font(.footnote).foregroundStyle(theme.textSecondary)
                        }
                        .id(Self.remindMeAnchor)
                        switchRow("Weekdays only", model.reminderWeekdaysOnly, note: GeneralSettingsModel.reminderWeekdaysOnlyNote)
                        switchRow(GeneralSettingsModel.returnedUnreadTitle, model.snoozeMarkUnread,
                                  note: GeneralSettingsModel.returnedUnreadNote)
                    } header: {
                        Text("Remind me")
                    } footer: {
                        Text(Self.remindMeNote)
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
            .phoneGroupedForm()
            .task {
                guard Self.rendersRemindMe else { return }
                try? await Task.sleep(for: .milliseconds(400))
                proxy.scrollTo(Self.remindMeAnchor, anchor: UnitPoint(x: 0.5, y: 0.2))
            }
        }
        .navigationTitle("General")
        .navigationBarTitleDisplayMode(.inline)
        .task { model.start() }
    }

    private static let remindMeAnchor = "settings.general.remindMe"

    // Why: the settings-general render shows the Remind me section, which sits below the fold
    private static var rendersRemindMe: Bool {
        #if DEBUG || OH_DEV_TOOLS
        PhoneLaunchScreen.current() == .settingsGeneral
        #else
        false
        #endif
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
