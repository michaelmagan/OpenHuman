import OpenHumanCore
import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// Blocked senders and domains, and what happens to new mail from them.
struct InboxBlockedSettingsPage: View {
    let phone: PhoneMail
    @State private var model: BlockedSettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: BlockedSettingsModel(environment: phone.environment))
    }

    var body: some View {
        List {
            Section {
                InboxFootnote("Mail from a blocked sender or domain skips the Inbox. Unblocking only stops the rule. "
                              + "Mail already filed stays where it is: search for it, or open All mail.")
                if let note = model.editNote { InboxFootnote(note, tone: .warning) }
            }
            InboxAccountPicker(accounts: model.accounts, selection: $model.account,
                               footer: "Each account has its own blocked list.")
            Section {
                Picker("By default", selection: Binding(get: { model.defaultDisposition },
                                                        set: { value in Task { await model.setDefault(value) } })) {
                    ForEach(BlockDisposition.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(!model.canEdit)
            } header: {
                Text("New mail from a blocked sender")
            } footer: {
                Text("A rule can choose differently below.")
            }
            Section("Add") {
                TextField("Address or domain", text: $model.newValue, prompt: Text(verbatim: "name@example.com or example.com"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                    .onSubmit { Task { await model.addTyped() } }
                    .accessibilityIdentifier("settings.blocked.value")
                Button("Block") { Task { await model.addTyped() } }
                    .disabled(!model.canEdit || model.isWorking || model.newValue.trimmingCharacters(in: .whitespaces).isEmpty)
                if let pending = model.pendingConfirmation {
                    InboxFootnote("You've written to \(pending.value). Block it anyway?", tone: .warning)
                    Button("Block Anyway") { Task { await model.confirmPending() } }
                    Button("Cancel", role: .cancel) { model.cancelPending() }
                }
            }
            Section(model.rules.isEmpty ? "Blocked" : "Blocked (\(model.rules.count))") {
                if model.hasLoaded && model.rules.isEmpty { InboxFootnote(emptyText) }
                ForEach(model.visibleRules) { rule in ruleRow(rule) }
                if !model.rules.isEmpty && model.visibleRules.isEmpty { InboxFootnote("Nothing matches that search.") }
            }
            if let change = model.lastChange, model.canUndoLastChange {
                Section {
                    Button("Undo: \(change.title)") { Task { await model.undoLastChange() } }
                }
            }
            if let error = model.errorMessage { Section { InboxErrorLine(text: error) } }
        }
        .inboxSettingsPage("Blocked", theme: theme)
        .searchable(text: $model.query, prompt: "Search blocked")
        .task { model.start() }
    }

    private var emptyText: String {
        "Nothing is blocked. Block a sender or a domain from a conversation, or add one here."
    }

    private func ruleRow(_ rule: BlockRule) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space1) {
            Text(rule.kind == .domain ? "\(rule.value) (whole domain)" : rule.value)
                .font(theme.body).foregroundStyle(theme.textPrimary)
            Text(model.dispositionText(rule)).font(theme.date).foregroundStyle(theme.textTertiary)
        }
        .swipeActions(edge: .trailing) {
            Button("Unblock", role: .destructive) { Task { await model.unblock(rule) } }
                .disabled(!model.canEdit || model.isWorking)
        }
        .contextMenu {
            Button("Use the Default") { Task { await model.setDisposition(nil, of: rule) } }
            ForEach(BlockDisposition.allCases, id: \.self) { choice in
                Button(choice.title) { Task { await model.setDisposition(choice, of: rule) } }
            }
            Button("Show Mail", systemImage: "magnifyingglass") {
                model.showMail(rule)
                phone.dismiss(.settings)
            }
            Button("Unblock", systemImage: "xmark.circle", role: .destructive) { Task { await model.unblock(rule) } }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Unblock") { Task { await model.unblock(rule) } }
    }
}
