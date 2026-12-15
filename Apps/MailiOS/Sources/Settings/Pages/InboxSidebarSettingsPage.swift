import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// Which mailboxes the mailbox list shows, and whether it offers every account's inbox in one list.
struct InboxSidebarSettingsPage: View {
    let phone: PhoneMail
    @State private var model: SidebarSettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: SidebarSettingsModel(environment: phone.environment))
    }

    var body: some View {
        Form {
            Section {
                Toggle("Show All Inboxes", isOn: Binding(get: { model.allInboxes.value },
                                                         set: { on in Task { await model.allInboxes.set(on) } }))
                    .disabled(!model.canEdit)
                    .accessibilityIdentifier("settings.sidebar.allInboxes")
            } header: {
                Text("Accounts")
            } footer: {
                Text(allInboxesFooter)
            }
            Section {
                ForEach(model.rows) { row in
                    Toggle(isOn: Binding(get: { model.isShown(row.folder) },
                                         set: { on in Task { await model.setShown(row.folder, on) } })) {
                        Label(row.folder.title, systemImage: row.folder.symbol)
                    }
                    .disabled(!model.canEdit)
                    .accessibilityHint(row.spokenHint)
                    .accessibilityIdentifier("settings.sidebar.\(row.id)")
                }
            } header: {
                Text(SidebarSettingsModel.foldersTitle)
            } footer: {
                Text("Hidden folders can still be found by searching, for example in:spam or in:trash.")
            }
            if let error = model.errorMessage { Section { InboxErrorLine(text: error) } }
        }
        .inboxSettingsPage("Mailboxes", theme: theme)
        .task { model.start() }
    }

    private var allInboxesFooter: String {
        let note = "Every account's inbox in one list, shown with the mailboxes."
        guard let status = SidebarSettingsModel.allInboxesStatus(accountCount: phone.router.accounts.count) else {
            return note
        }
        return note + " " + status
    }
}
