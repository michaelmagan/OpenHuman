import MailFeatures
import MailModel
import MailRender
import MailTheme
import MailUI
import OpenHumanCore
import SwiftUI

/// Edits one snippet. The body is edited as rich text, with the same editor and formatting bar as a message.
struct InboxSnippetEditorSheet: View {
    let model: SnippetSettingsModel
    let environment: AppEnvironment
    @State private var initialBody: RichTextDocument?
    @State private var latestBody = RichTextDocument()
    @State private var edited = false
    @State private var addingFiles = false
    @State private var confirmingDelete = false
    @State private var saveError: String?
    @State private var isSaving = false
    @Environment(\.touch) private var theme

    private var draft: SnippetSettingsModel.Draft? { model.draft }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: text(\.name))
                        .accessibilityIdentifier("settings.snippets.name")
                    TextField("Shortcut", text: text(\.shortcut), prompt: Text("Typed after ;;"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    if let conflict = model.shortcutConflict { Text(conflict).foregroundStyle(theme.textDanger) }
                }
                Section {
                    TextField("Subject", text: text(\.subject), prompt: Text("Optional"))
                    TextField("To", text: text(\.to), prompt: Text("Optional"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                    TextField("Cc", text: text(\.cc), prompt: Text("Optional"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                    TextField("Bcc", text: text(\.bcc), prompt: Text("Optional"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                } header: {
                    Text("Added when inserted")
                } footer: {
                    if let problem = model.recipientProblem { Text(problem).foregroundStyle(theme.textDanger) }
                }
                bodySection
                variablesSection
                filesSection
                if let error = saveError ?? model.errorMessage { Section { InboxErrorLine(text: error) } }
                if let draft, !draft.isNew {
                    Section {
                        Button("Delete Snippet", role: .destructive) { confirmingDelete = true }
                            .disabled(!model.canEdit)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle(draft?.isNew == false ? "Edit snippet" : "New snippet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancelEdit() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }.disabled(!model.canSave || isSaving)
                }
            }
            .fileImporter(isPresented: $addingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                Task { await addFiles(urls) }
            }
            .alert("Delete this snippet?", isPresented: $confirmingDelete) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    if let id = draft?.id {
                        model.askToDelete(id)
                        Task { await model.confirmDelete() }
                    }
                }
            } message: {
                Text("It is removed from this iPhone.")
            }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder private var bodySection: some View {
        Section {
            if let initialBody {
                SnippetBodyEditor(initial: initialBody) { changed in
                    edited = true
                    latestBody = changed
                    model.draft?.body = SnippetRichBody.plain(from: changed)
                }
            }
        } header: {
            Text("Body")
        }
        .onAppear(perform: loadBody)
    }

    /// The editor starts from the stored HTML, so formatting made on the Mac is there to edit.
    private func loadBody() {
        guard initialBody == nil, let draft else { return }
        let html = model.snippets.first(where: { $0.id == draft.id })?.bodyHTML ?? SnippetBody.html(fromPlain: draft.body)
        let loaded = SnippetRichBody.document(fromHTML: html)
        initialBody = loaded
        latestBody = loaded
    }

    @ViewBuilder private var variablesSection: some View {
        let variables = model.variables
        if !variables.isEmpty {
            Section("Variables") {
                ForEach(variables, id: \.name) { variable in
                    if variable.isBuiltIn {
                        LabeledContent("{{\(variable.name)}}", value: "Filled automatically")
                    } else {
                        TextField("{{\(variable.name)}}",
                                  text: Binding(get: { draft?.defaults[variable.name] ?? "" },
                                                set: { model.setDefault($0, for: variable.name) }),
                                  prompt: Text("Default"))
                    }
                }
            }
        }
    }

    private var filesSection: some View {
        Section {
            ForEach(draft?.attachments ?? [], id: \.self) { file in
                HStack {
                    Label(file.filename, systemImage: "paperclip").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                        .font(theme.date).foregroundStyle(theme.textTertiary)
                }
                .swipeActions { Button("Remove", role: .destructive) { model.removeAttachment(file) } }
                .accessibilityElement(children: .combine)
                .accessibilityAction(named: "Remove") { model.removeAttachment(file) }
            }
            Button("Add Files") { addingFiles = true }
                .disabled(!model.canEdit || model.isAddingFiles)
                .accessibilityIdentifier("settings.snippets.addFiles")
            if model.isAddingFiles { ProgressView() }
        } header: {
            Text("Files")
        } footer: {
            Text("Inserting the snippet attaches these files. Up to 10 MB each, 25 MB together.")
        }
    }

    private func text(_ path: WritableKeyPath<SnippetSettingsModel.Draft, String>) -> Binding<String> {
        Binding(get: { model.draft?[keyPath: path] ?? "" }, set: { model.draft?[keyPath: path] = $0 })
    }

    private func addFiles(_ urls: [URL]) async {
        let scoped = urls.map { $0.startAccessingSecurityScopedResource() }
        defer { for (url, ok) in zip(urls, scoped) where ok { url.stopAccessingSecurityScopedResource() } }
        await model.addFiles(urls)
    }

    /// Saves the draft with the body as HTML, the same format the Mac stores. A body that was not touched keeps the
    /// HTML it was opened with.
    private func save() async {
        guard model.canSave, let draft, let commands = environment.commands else { return }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        let original = model.snippets.first(where: { $0.id == draft.id })?.bodyHTML
        let snippet = SnippetRichBody.snippet(from: draft, document: latestBody, originalHTML: original, edited: edited,
                                              variables: model.variables)
        do {
            _ = try await commands.upsertSnippet(snippet)
            model.cancelEdit()
        } catch {
            saveError = (error as? MailPortError)?.description ?? "That snippet couldn't be saved."
        }
    }
}
