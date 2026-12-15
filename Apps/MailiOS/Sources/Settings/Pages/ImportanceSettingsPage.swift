import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// Importance rules: who and what is always or never important, grouped by what the rule matches.
struct ImportanceSettingsPage: View {
    let phone: PhoneMail
    @State private var model: ImportanceSettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: ImportanceSettingsModel(environment: phone.environment))
    }

    var body: some View {
        List {
            InboxAccountPicker(accounts: model.accounts, selection: $model.account,
                               footer: "Each account has its own rules.")
            if let note = model.editNote { Section { InboxFootnote(note, tone: .warning) } }
            Section {
                Button("Add Rule") { model.beginAdd() }
                    .disabled(!model.canEdit)
                    .accessibilityIdentifier("settings.importance.add")
                if let change = model.lastChange, model.canUndoLastChange {
                    Button("Undo: \(change.title)") { Task { await model.undoLastChange() } }
                }
            } footer: {
                Text(ImportanceSettingsModel.precedenceNote)
            }
            if model.hasLoaded && model.groups.isEmpty {
                Section { InboxFootnote(ImportanceSettingsModel.emptyText) }
            }
            ForEach(model.groups) { group in
                Section {
                    ForEach(group.rows) { row in ruleRow(row) }
                } header: {
                    Text(group.title)
                } footer: {
                    if let footnote = group.footnote { Text(footnote) }
                }
            }
            Section {
                Toggle(ImportanceSettingsModel.sendsToGmailTitle,
                       isOn: Binding(get: { model.sendsToGmail.value },
                                     set: { on in Task { await model.sendsToGmail.set(on) } }))
                    .disabled(!model.availability.canEditSettings)
            } footer: {
                Text(ImportanceSettingsModel.sendsToGmailDetail)
            }
            if let error = model.errorMessage ?? model.sendsToGmail.errorMessage {
                Section { InboxErrorLine(text: error) }
            }
        }
        .inboxSettingsPage("Importance", theme: theme)
        .sheet(isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.cancelEdit() } })) {
            InboxImportanceRuleSheet(model: model)
        }
        .task { model.start() }
    }

    private func ruleRow(_ row: ImportanceSettingsModel.RuleRow) -> some View {
        Button { model.beginEdit(row) } label: {
            VStack(alignment: .leading, spacing: theme.tokens.space1) {
                Text(row.title).font(theme.body).foregroundStyle(theme.textPrimary)
                if let detail = row.detail {
                    Text(detail).font(theme.date).foregroundStyle(theme.textTertiary)
                }
            }
        }
        .disabled(!row.isEditable || !model.canEdit)
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) { Task { await model.delete(row) } }
                .disabled(!model.canEdit)
        }
        .accessibilityLabel(row.title)
    }
}

/// Add or change one importance rule.
struct InboxImportanceRuleSheet: View {
    let model: ImportanceSettingsModel
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Match", selection: Binding(get: { model.draft?.match ?? .sender },
                                                       set: { model.draft?.match = $0 })) {
                        ForEach(ImportanceSettingsModel.editableMatches, id: \.self) {
                            Text(ImportanceSettingsModel.matchTitle($0)).tag($0)
                        }
                    }
                    Picker("Importance", selection: Binding(get: { model.draft?.effect ?? .important },
                                                            set: { model.draft?.effect = $0 })) {
                        Text("Always important").tag(ImportanceRuleEffect.important)
                        Text("Never important").tag(ImportanceRuleEffect.neverImportant)
                    }
                    TextField(ImportanceSettingsModel.matchTitle(model.draft?.match ?? .sender),
                              text: Binding(get: { model.draft?.value ?? "" }, set: { model.draft?.value = $0 }),
                              prompt: Text(ImportanceSettingsModel.prompt(for: model.draft?.match ?? .sender)))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("settings.importance.value")
                } footer: {
                    if let check = model.draftCheck {
                        Text(check.text).foregroundStyle(check.isProblem ? theme.textDanger : theme.textSecondary)
                    }
                }
                if let error = model.errorMessage { Section { InboxErrorLine(text: error) } }
            }
            .scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle(model.draft?.id == nil ? "New rule" : "Edit rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancelEdit() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await model.save() } }.disabled(!model.canSave)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
