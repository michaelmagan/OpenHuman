import MailActions
import MailFeatures
import MailModel
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Picking one of the addresses the account can send from.
struct FromPickerSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var current: ComposeSession? { phone.compose.session(id: session) }

    var body: some View {
        NavigationStack {
            List {
                if let current {
                    ForEach(current.fromChoices) { identity in
                        Button {
                            current.chooseFrom(identity)
                            dismiss()
                        } label: {
                            HStack(spacing: theme.tokens.space3) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(identity.display)
                                        .font(theme.body)
                                        .foregroundStyle(theme.textPrimary)
                                    if let note = Self.note(identity) {
                                        Text(note)
                                            .font(theme.caption)
                                            .foregroundStyle(identity.needsVerification ? theme.textWarning : theme.textSecondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                if identity == current.from {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(theme.accent)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(identity == current.from ? .isSelected : [])
                        .accessibilityIdentifier("compose.from.choice")
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("From")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    static func note(_ identity: FromIdentity) -> String? {
        if identity.needsVerification { return String(localized: "Not verified in Gmail: sending may fail") }
        return identity.isGmailDefault ? String(localized: "Gmail default") : nil
    }
}

/// Where an attachment comes from: Files, the photo library or the camera. Pictures from Photos and the camera go
/// into the text; files are attached.
struct AttachmentSourceSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var cameraShown = false
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var current: ComposeSession? { phone.compose.session(id: session) }

    private var offersOriginals: Bool {
        guard let current else { return false }
        return (current.mode == .reply || current.mode == .replyAll) && current.replyTo != nil
    }

    var body: some View {
        NavigationStack {
            List {
                row("Files", symbol: "folder", id: "compose.attach.files") { importing = true }
                PhotosPicker(selection: $photos, maxSelectionCount: 10, matching: .images) {
                    Label("Photos", systemImage: "photo").frame(minHeight: 44)
                }
                .accessibilityIdentifier("compose.attach.photos")
                if CameraPicker.isAvailable {
                    row("Camera", symbol: "camera", id: "compose.attach.camera") { cameraShown = true }
                }
                if offersOriginals, let current {
                    row("Original attachments", symbol: "paperclip", id: "compose.attach.originals") {
                        phone.compose.perform(.includeOriginalAttachments, in: current)
                        dismiss()
                    }
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
            }
            .listStyle(.plain)
            .navigationTitle("Add attachment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, let current else { return }
            Self.attach(urls, to: current)
            dismiss()
        }
        .fullScreenCover(isPresented: $cameraShown) {
            CameraPicker(picked: { image in
                cameraShown = false
                if let current, let picture = PhotoImport.prepare(image: image) { Self.insert(picture, into: current) }
                dismiss()
            }, cancelled: { cameraShown = false })
            .ignoresSafeArea()
        }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            Task { await insert(items) }
        }
    }

    private func row(_ title: LocalizedStringKey, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .foregroundStyle(theme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func insert(_ items: [PhotosPickerItem]) async {
        busy = true
        defer {
            busy = false
            photos = []
        }
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self), let picture = PhotoImport.prepare(data: data),
                  let current else { continue }
            Self.insert(picture, into: current)
        }
        dismiss()
    }

    /// Files from the document picker are only readable while their security scope is open; the session copies them.
    static func attach(_ urls: [URL], to session: ComposeSession) {
        let opened = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { opened.forEach { $0.stopAccessingSecurityScopedResource() } }
        session.attach(urls)
    }

    static func insert(_ picture: (data: Data, fileExtension: String), into session: ComposeSession) {
        guard let ref = session.addInlineImage(data: picture.data, fileExtension: picture.fileExtension) else { return }
        (session.editor as? ComposerEditorView.Coordinator)?.insertImage(ref)
    }
}

/// A message that is already scheduled: its time, and the ways to change it.
struct SendLaterSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var current: ComposeSession? { phone.compose.session(id: session) }

    var body: some View {
        NavigationStack {
            List {
                if let current {
                    if let sendAt = current.sendAt {
                        Text("Sends at \(phone.compose.formatSendAt(sendAt))")
                            .font(theme.body)
                            .foregroundStyle(theme.textSecondary)
                            .frame(minHeight: 44, alignment: .leading)
                    }
                    action("Reschedule…", symbol: "clock", id: "compose.sendLater.reschedule") {
                        ComposeSendFlow.pickSendTime(phone, current)
                    }
                    if current.sendAt != nil {
                        action("Cancel send later", symbol: "xmark", id: "compose.sendLater.cancel") {
                            ComposeSendFlow.cancelSendLater(phone, current)
                            dismiss()
                        }
                    }
                    action("Send now", symbol: "paperplane", id: "compose.sendLater.sendNow") {
                        dismiss()
                        phone.send(current)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Send later")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func action(_ title: LocalizedStringKey, symbol: String, id: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: symbol)
                .foregroundStyle(theme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

// Placeholder. Replace this type with the real implementation; keep its name, initializer and signature.
struct SnippetPickerSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID

    var body: some View { ComingSoonSheet(title: "Snippets") }
}
