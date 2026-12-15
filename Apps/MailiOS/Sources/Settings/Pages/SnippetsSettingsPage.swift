import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI
import UniformTypeIdentifiers

/// Snippets: reusable text inserted with `;;` while writing. Create, edit, delete, import and export.
struct SnippetsSettingsPage: View {
    let phone: PhoneMail
    @State private var model: SnippetSettingsModel
    @State private var transfer: SnippetTransferModel
    @State private var exporting: InboxSettingsFile?
    @State private var importing = false
    @State private var transferNote: String?
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: SnippetSettingsModel(environment: phone.environment))
        _transfer = State(initialValue: SnippetTransferModel(environment: phone.environment))
    }

    var body: some View {
        List {
            if let note = model.availability.storedItemsNote { Section { InboxFootnote(note, tone: .warning) } }
            Section {
                Button("New Snippet") { model.beginNew() }
                    .disabled(!model.canEdit)
                    .accessibilityIdentifier("settings.snippets.new")
            }
            Section {
                if model.snippets.isEmpty { InboxFootnote("No snippets yet. Snippets are reusable text you insert with ;; while writing.") }
                ForEach(model.visible) { snippet in
                    Button { model.beginEdit(snippet) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: theme.tokens.space1) {
                                Text(snippet.name).font(theme.body).foregroundStyle(theme.textPrimary)
                                Text(preview(snippet)).font(theme.date).foregroundStyle(theme.textTertiary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if let shortcut = snippet.shortcut {
                                Text(";;" + shortcut).font(theme.snippet.monospaced()).foregroundStyle(theme.textSecondary)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Delete", role: .destructive) { model.askToDelete(snippet.id) }
                            .disabled(!model.canEdit)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(snippet.name)
                    .accessibilityValue(snippet.shortcut.map { ";;" + $0 } ?? "")
                    .accessibilityAddTraits(.isButton)
                }
            } header: {
                if !model.snippets.isEmpty { Text("Snippets") }
            }
            fileSection
        }
        .inboxSettingsPage("Snippets", theme: theme)
        .searchable(text: $model.searchText, prompt: "Search snippets")
        .sheet(isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.cancelEdit() } })) {
            InboxSnippetEditorSheet(model: model, environment: phone.environment)
        }
        .alert("Delete this snippet?", isPresented: Binding(get: { model.confirmingDelete != nil },
                                                            set: { if !$0 { model.cancelDelete() } })) {
            Button("Cancel", role: .cancel) { model.cancelDelete() }
            Button("Delete", role: .destructive) { Task { await model.confirmDelete() } }
        } message: {
            Text("It is removed from this iPhone.")
        }
        .fileExporter(isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
                      document: exporting, contentType: .json, defaultFilename: "Mail snippets") { result in
            if case .failure = result {
                transferNote = "The file couldn't be saved."
            } else {
                transferNote = transfer.message.map { "Snippets exported. " + $0 } ?? "Snippets exported."
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            Task { await prepareImport(url) }
        }
        .task { model.start() }
    }

    private func preview(_ snippet: SnippetInfo) -> String {
        SnippetBody.plain(fromHTML: snippet.bodyHTML).replacingOccurrences(of: "\n", with: " ")
    }

    @ViewBuilder private var fileSection: some View {
        Section {
            Button("Export Snippets") { Task { await exportSnippets() } }
                .disabled(model.snippets.isEmpty)
                .accessibilityIdentifier("settings.snippets.export")
            Button("Import Snippets") { importing = true }
                .disabled(!model.canEdit)
                .accessibilityIdentifier("settings.snippets.import")
            if let preview = transfer.preview {
                InboxFootnote(preview.summary)
                if let detail = preview.detail { InboxFootnote(detail) }
                if preview.shortcutsDropped > 0 {
                    InboxFootnote("\(preview.shortcutsDropped) shortcut(s) are already used here and are left off.")
                }
                if let note = preview.storedItemsNote { InboxFootnote(note, tone: .warning) }
                Button("Import") { Task { transferNote = await transfer.applyImport() } }
                    .disabled(preview.isEmpty || preview.storedItemsNote != nil)
                Button("Cancel", role: .cancel) { transfer.cancelImport() }
            }
            if let transferNote { InboxFootnote(transferNote) }
        } header: {
            Text("File")
        }
    }

    private func exportSnippets() async {
        do {
            exporting = InboxSettingsFile(data: try await transfer.export())
        } catch {
            transferNote = "The snippets couldn't be read."
        }
    }

    private func prepareImport(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            transferNote = "That file couldn't be read."
            return
        }
        do {
            _ = try await transfer.prepareImport(data)
            transferNote = nil
        } catch {
            transferNote = (error as? SnippetTransferError)?.description ?? "That file couldn't be read."
        }
    }
}
