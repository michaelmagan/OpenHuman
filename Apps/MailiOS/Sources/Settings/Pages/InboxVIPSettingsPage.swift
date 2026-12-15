import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// VIP senders and the people Mail suggests as VIPs.
struct InboxVIPSettingsPage: View {
    let phone: PhoneMail
    @State private var model: VIPSettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: VIPSettingsModel(environment: phone.environment))
    }

    var body: some View {
        List {
            InboxAccountPicker(accounts: model.accounts, selection: $model.account,
                               footer: "Each account has its own VIPs.")
            Section {
                if model.vips.isEmpty {
                    InboxFootnote("No VIPs yet. Mark one from a conversation, or accept a suggestion below.")
                }
                ForEach(model.vips, id: \.self) { email in
                    Text(email).font(theme.body).foregroundStyle(theme.textPrimary)
                }
            } header: {
                Text("VIPs")
            } footer: {
                Text("A VIP's mail is always important. To remove one, delete its rule under Importance.")
            }
            Section {
                Toggle(VIPSettingsModel.suggestTitle,
                       isOn: Binding(get: { model.suggestEnabled }, set: { on in Task { await model.setSuggestEnabled(on) } }))
                if model.suggestEnabled {
                    if model.suggestions.isEmpty { InboxFootnote(VIPSettingsModel.emptyText) }
                    ForEach(model.suggestions) { suggestion in suggestionRow(suggestion) }
                    Button("Reset Suggestions") { Task { await model.resetSuggestions() } }
                }
            } header: {
                Text("Suggestions")
            } footer: {
                Text(suggestionsFooter)
            }
            if let notice = model.notice {
                Section {
                    InboxFootnote(notice)
                    if model.canUndo { Button("Undo") { Task { await model.undoLastChange() } } }
                }
            }
            if let error = model.errorMessage { Section { InboxErrorLine(text: error) } }
        }
        .inboxSettingsPage("VIPs", theme: theme)
        .task { model.start() }
    }

    private var suggestionsFooter: String {
        "Mail suggests people you reply to often (at least 3 replies in 30 days), from the mail on this iPhone. "
            + "Nothing changes until you say yes. \(VIPSettingsModel.resetDetail)"
    }

    private func suggestionRow(_ suggestion: VIPSuggestion) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            VStack(alignment: .leading, spacing: theme.tokens.space1) {
                Text(suggestion.displayName).font(theme.body).foregroundStyle(theme.textPrimary)
                Text("\(suggestion.email) · \(suggestion.recentReplies) replies")
                    .font(theme.date).foregroundStyle(theme.textTertiary)
            }
            HStack(spacing: theme.tokens.space3) {
                Button("Make VIP") { Task { await model.accept(suggestion) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canMarkVIPs || model.isWorking)
                Button("Not Now") { Task { await model.decline(suggestion) } }
                    .buttonStyle(.bordered)
                    .disabled(model.isWorking)
            }
            .controlSize(.small)
        }
        .accessibilityElement(children: .contain)
    }
}
