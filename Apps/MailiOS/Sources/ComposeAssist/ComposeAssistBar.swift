import MailFeatures
import MailModel
import SwiftUI

/// The suggestions above the compose buttons: contacts while an `@name` is being typed, snippets while `;;name`
/// is. It takes no room when neither is open.
struct ComposeAssistBar: View {
    let session: ComposeSession
    @Environment(\.touch) private var theme

    var body: some View {
        if let picker = session.mentionPicker, !picker.rows.isEmpty {
            strip(id: "compose.mentions") {
                ForEach(picker.rows) { row in
                    chip(title: row.displayName, detail: row.address.name == nil ? nil : row.address.email,
                         id: "compose.mention") { picker.choose(row) }
                }
            }
        } else if let picker = session.snippetPicker, session.snippetTriggerRange != nil {
            strip(id: "compose.snippetSuggestions") {
                if picker.rows.isEmpty {
                    Text(picker.isEmpty ? "No snippets" : "No matching snippets")
                        .font(theme.snippet)
                        .foregroundStyle(theme.textSecondary)
                        .frame(minHeight: 44)
                }
                ForEach(picker.rows) { row in
                    chip(title: row.snippet.name, detail: row.snippet.shortcut.map { ";;" + $0 },
                         id: "compose.snippetSuggestion") { picker.choose(row.snippet) }
                }
            }
        }
    }

    private func strip<Content: View>(id: String, @ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: theme.tokens.space2) { content() }
                .padding(.horizontal, theme.tokens.space4)
                .padding(.vertical, theme.tokens.space1)
        }
        .overlay(alignment: .top) {
            Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
        }
        .accessibilityIdentifier(id)
    }

    private func chip(title: String, detail: String?, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(theme.chip).foregroundStyle(theme.textPrimary).lineLimit(1)
                if let detail {
                    Text(detail).font(theme.caption).foregroundStyle(theme.textSecondary).lineLimit(1)
                }
            }
            .padding(.horizontal, theme.tokens.space3)
            .frame(minHeight: 44)
            .background(Capsule().fill(theme.accentSubtle))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
