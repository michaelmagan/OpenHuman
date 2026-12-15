import MailFeatures
import MailModel
import MailTheme
import MailUI
import OpenHumanCore
import SwiftUI

/// Edits one snippet. The body is plain text. A snippet that was formatted elsewhere (for example on the Mac) keeps
/// its formatting unless the body is replaced here.
struct InboxSnippetEditorSheet: View {
    let model: SnippetSettingsModel
    let environment: AppEnvironment
    @State private var replacingFormatting = false
    @State private var addingFiles = false
    @State private var confirmingDelete = false
    @State private var saveError: String?
    @State private var isSaving = false
    @Environment(\.touch) private var theme

    private var draft: SnippetSettingsModel.Draft? { model.draft }
    private var keepsFormatting: Bool { (draft?.hadFormatting ?? false) && !replacingFormatting }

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
            if keepsFormatting {
                Text(draft?.body ?? "")
                    .font(theme.body)
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Body, formatted")
                Button("Replace with Plain Text") { replacingFormatting = true }
            } else {
                TextEditor(text: text(\.body))
                    .font(theme.body)
                    .frame(minHeight: 160)
                    .accessibilityLabel("Body")
                    .accessibilityIdentifier("settings.snippets.body")
            }
        } header: {
            Text("Body")
        } footer: {
            if keepsFormatting {
                Text("This snippet has formatting that is edited on the Mac. It is kept as it is. Replacing the body here saves plain text.")
            } else if draft?.hadFormatting == true {
                Text("Saving keeps the text and drops the formatting.").foregroundStyle(theme.textWarning)
            }
        }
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

    /// Saves the draft. A formatted snippet whose body was not replaced keeps its original HTML; everything else
    /// goes through the same path as the Mac's editor.
    private func save() async {
        guard keepsFormatting, let draft, let commands = environment.commands,
              let original = model.snippets.first(where: { $0.id == draft.id }) else {
            await model.save()
            return
        }
        guard model.canSave else { return }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        let subject = draft.subject.trimmingCharacters(in: .whitespaces)
        let variables = model.variables.filter { !$0.isBuiltIn }.map {
            SnippetVariableInfo(name: $0.name, defaultValue: draft.defaults[$0.name].flatMap { $0.isEmpty ? nil : $0 })
        }
        let snippet = SnippetInfo(
            id: draft.id, account: draft.account, name: draft.name.trimmingCharacters(in: .whitespaces),
            shortcut: SnippetSettingsModel.normalizedShortcut(draft.shortcut), subject: subject.isEmpty ? nil : subject,
            bodyHTML: original.bodyHTML, variables: variables, useCount: draft.useCount,
            to: SnippetSettingsModel.recipients(draft.to), cc: SnippetSettingsModel.recipients(draft.cc),
            bcc: SnippetSettingsModel.recipients(draft.bcc), attachments: draft.attachments)
        do {
            _ = try await commands.upsertSnippet(snippet)
            model.cancelEdit()
        } catch {
            saveError = (error as? MailPortError)?.description ?? "That snippet couldn't be saved."
        }
    }
}
