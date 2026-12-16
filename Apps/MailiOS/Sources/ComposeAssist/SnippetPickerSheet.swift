import MailFeatures
import MailModel
import SwiftUI

/// Picking a snippet to put into the message at the cursor.
struct SnippetPickerSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var current: ComposeSession? { phone.compose.session(id: session) }

    var body: some View {
        NavigationStack {
            Group {
                if let current {
                    list(of: Self.matching(current.snippets, query: query), in: current)
                }
            }
            .navigationTitle("Snippets")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search snippets")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    @ViewBuilder private func list(of snippets: [SnippetInfo], in current: ComposeSession) -> some View {
        if snippets.isEmpty {
            Text(current.snippets.isEmpty ? "No snippets yet. Add them in Settings." : "No matching snippets")
                .font(theme.body)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(theme.tokens.space5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(snippets) { snippet in
                Button {
                    ComposeAssist.choose(snippet, in: current)
                    dismiss()
                } label: {
                    row(snippet)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("compose.snippet.choice")
            }
            .listStyle(.plain)
        }
    }

    private func row(_ snippet: SnippetInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(snippet.name).font(theme.bodyStrong).foregroundStyle(theme.textPrimary).lineLimit(1)
                Spacer(minLength: 0)
                if let shortcut = snippet.shortcut {
                    Text(";;" + shortcut).font(theme.snippet.monospaced()).foregroundStyle(theme.textSecondary)
                }
            }
            Text(SnippetPickerModel.preview(snippet.bodyHTML))
                .font(theme.snippet)
                .foregroundStyle(theme.textTertiary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Name, shortcut or body contains the words typed; no query lists everything in the order the store gives.
    static func matching(_ snippets: [SnippetInfo], query: String) -> [SnippetInfo] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return snippets }
        return snippets.filter { snippet in
            let haystack = (snippet.name + " " + (snippet.shortcut ?? "") + " " + SnippetPickerModel.preview(snippet.bodyHTML))
                .lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }
}
