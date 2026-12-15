import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// Inbox cleanup suggestions and the senders and domains that are always or never included.
struct InboxCleanupSettingsPage: View {
    let phone: PhoneMail
    @State private var model: InboxAutomationSettingsModel
    @State private var newTarget = ""
    @State private var newChoice: ArchiveSuggestionOverride = .never
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: InboxAutomationSettingsModel(environment: phone.environment))
    }

    private var canEdit: Bool { model.availability.canEditSettings }
    private var rules: CleanupRulesModel { model.cleanupRules }

    var body: some View {
        Form {
            Section {
                Toggle("Suggest cleaning up the inbox", isOn: binding(model.suggestCleanup))
                    .disabled(!canEdit)
                Picker("Ask when the inbox holds more than", selection: binding(model.cleanupThreshold)) {
                    ForEach(InboxAutomationSettingsModel.thresholdChoices, id: \.self) {
                        Text(InboxAutomationSettingsModel.thresholdTitle($0)).tag($0)
                    }
                }
                .disabled(!canEdit || !model.suggestCleanup.value)
                Picker("Suggest conversations older than", selection: binding(model.cleanupAgeDays)) {
                    ForEach(InboxAutomationSettingsModel.ageChoices, id: \.self) {
                        Text(InboxAutomationSettingsModel.ageTitle($0)).tag($0)
                    }
                }
                .disabled(!canEdit || !model.suggestCleanup.value)
            } header: {
                Text("Inbox")
            } footer: {
                Text(InboxAutomationSettingsModel.cleanupNote)
            }
            Section {
                ForEach(rules.entries) { entry in
                    HStack {
                        Text(entry.title).font(theme.body).foregroundStyle(theme.textPrimary)
                        Spacer(minLength: 0)
                        Picker(entry.title, selection: Binding(get: { entry.choice },
                                                               set: { choice in Task { await rules.set(entry.target, choice) } })) {
                            ForEach([ArchiveSuggestionOverride.always, .never], id: \.self) {
                                Text(CleanupRulesModel.title($0)).tag($0)
                            }
                        }
                        .labelsHidden()
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Remove", role: .destructive) { Task { await rules.remove(entry.target) } }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Remove") { Task { await rules.remove(entry.target) } }
                }
                .disabled(!canEdit)
            } header: {
                Text(CleanupRulesModel.sectionTitle)
            } footer: {
                Text(CleanupRulesModel.note)
            }
            Section {
                TextField("Sender or domain", text: $newTarget, prompt: Text(verbatim: "dana@example.com or example.com"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                    .onSubmit(add)
                Picker("Choice", selection: $newChoice) {
                    ForEach([ArchiveSuggestionOverride.always, .never], id: \.self) {
                        Text(CleanupRulesModel.title($0)).tag($0)
                    }
                }
                Button("Add", action: add)
                    .disabled(newTarget.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("Add a sender or domain")
            } footer: {
                if let error = model.errorMessage { Text(error).foregroundStyle(theme.textDanger) }
            }
            .disabled(!canEdit)
        }
        .inboxSettingsPage("Cleanup", theme: theme)
        .task { model.start() }
    }

    private func add() {
        let text = newTarget, choice = newChoice
        Task { if await rules.add(text, choice: choice) { newTarget = "" } }
    }

    private func binding<Value>(_ setting: StoredSetting<Value>) -> Binding<Value> {
        Binding(get: { setting.value }, set: { value in Task { await setting.set(value) } })
    }
}
