import MailModel
import MailTheme
import MailUI
import OpenHumanCore
import SwiftUI
import UniformTypeIdentifiers

/// A footnote line used under sections of the inbox settings pages.
struct InboxFootnote: View {
    enum Tone { case plain, warning, danger }

    let text: String
    var tone: Tone = .plain
    @Environment(\.touch) private var theme

    init(_ text: String, tone: Tone = .plain) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Text(text)
            .font(theme.snippet)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var color: Color {
        switch tone {
        case .plain: theme.textSecondary
        case .warning: theme.textWarning
        case .danger: theme.textDanger
        }
    }
}

/// Shows an error line only when there is one.
struct InboxErrorLine: View {
    let text: String?

    var body: some View {
        if let text { InboxFootnote(text, tone: .danger) }
    }
}

/// An account choice shown above per-account settings when more than one account is signed in.
struct InboxAccountPicker: View {
    let accounts: [Account]
    @Binding var selection: AccountID?
    let footer: String

    var body: some View {
        if accounts.count > 1 {
            Section {
                Picker("Account", selection: $selection) {
                    ForEach(accounts) { Text($0.alias ?? $0.email).tag(Optional($0.id)) }
                }
                .accessibilityIdentifier("settings.inbox.account")
            } footer: {
                Text(footer)
            }
        }
    }
}

/// A JSON file handed to the exporter.
struct InboxSettingsFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

extension View {
    /// The common look of a settings page: grouped form on the window colour.
    func inboxSettingsPage(_ title: String, theme: TouchTheme) -> some View {
        scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
