import MailFeatures
import MailModel
import OpenHumanCore
import QuickLook
import SwiftUI
import UIKit

/// The files of a message under its text. A tap opens the file in Quick Look (see `AttachmentPreviewSheet`).
struct AttachmentList: View {
    let phone: PhoneMail
    let thread: ThreadKey
    let files: [AttachmentInfo]
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            ForEach(files) { file in
                Button {
                    phone.present(.attachment(PhoneAttachmentRef(thread: thread, attachmentID: String(file.id))))
                } label: {
                    HStack(spacing: theme.tokens.space2) {
                        let risky = AttachmentRisk.of(filename: file.filename) != nil
                        Image(systemName: risky ? "exclamationmark.triangle" : "paperclip")
                            .foregroundStyle(risky ? theme.textWarning : theme.textSecondary)
                            .accessibilityHidden(true)
                        Text(file.filename).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(ReaderFormatting.size(file.size))
                            .foregroundStyle(theme.textTertiary)
                    }
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, theme.tokens.space3)
                    .frame(minHeight: 44)
                    .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD).fill(theme.sunken))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the attachment")
            }
        }
        .padding(.top, theme.tokens.space1)
    }
}

/// Downloads one attachment and shows it in Quick Look, with Share and Save to Files.
struct AttachmentPreviewSheet: View {
    let phone: PhoneMail
    let attachment: PhoneAttachmentRef

    private enum Phase: Equatable {
        case starting
        case confirm(String)
        case loading
        case ready(URL)
        case failed(String)
    }

    @State private var phase: Phase = .starting
    @State private var saving = false
    @State private var folder: URL?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var target: (reader: ReaderModel, message: MessageKey, info: AttachmentInfo)? {
        guard let reader = phone.reader, reader.thread == attachment.thread else { return nil }
        for message in reader.messages {
            if let info = message.summary.attachments.first(where: { String($0.id) == attachment.attachmentID }) {
                return (reader, message.id, info)
            }
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.window.ignoresSafeArea())
                .navigationTitle(target?.info.filename ?? "Attachment")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    if case .ready(let url) = phase {
                        ToolbarItemGroup(placement: .primaryAction) {
                            SwiftUI.ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                                .accessibilityLabel("Share")
                            Button { saving = true } label: { Image(systemName: "folder.badge.plus") }
                                .accessibilityLabel("Save to Files")
                        }
                    }
                }
        }
        .sheet(isPresented: $saving) {
            if case .ready(let url) = phase { FileExporter(url: url) { saving = false } }
        }
        .task { await start() }
        .onDisappear { if let folder { try? FileManager.default.removeItem(at: folder) } }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .starting:
            ProgressView().tint(theme.textSecondary)
        case .loading:
            VStack(spacing: theme.tokens.space3) {
                ProgressView().tint(theme.textSecondary)
                Text("Downloading").font(theme.snippet).foregroundStyle(theme.textSecondary)
            }
            .accessibilityElement(children: .combine)
        case .confirm(let message):
            VStack(spacing: theme.tokens.space4) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(.largeTitle))
                    .foregroundStyle(theme.textWarning)
                    .accessibilityHidden(true)
                Text(message)
                    .font(theme.body)
                    .foregroundStyle(theme.textPrimary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await load() }
                } label: {
                    Text("Open anyway")
                        .font(theme.bodyStrong)
                        .foregroundStyle(theme.onAccent)
                        .padding(.horizontal, theme.tokens.space6)
                        .frame(minHeight: 48)
                        .background(Capsule().fill(theme.accent))
                }
                .buttonStyle(.plain)
            }
            .padding(theme.tokens.space6)
        case .ready(let url):
            QuickLookPreview(url: url)
                .ignoresSafeArea(edges: .bottom)
        case .failed(let message):
            ReaderNotice(text: message).padding(theme.tokens.space4)
        }
    }

    private func start() async {
        guard let target else {
            phase = .failed("This attachment isn't available.")
            return
        }
        if let risk = AttachmentRisk.of(filename: target.info.filename) {
            phase = .confirm("Open \u{201C}\(ReaderFormatting.safeFilename(target.info.filename))\u{201D}? "
                + Self.riskText(risk) + " Open it only if you expected it.")
            return
        }
        await load()
    }

    private func load() async {
        guard let target else { return }
        phase = .loading
        do {
            let source = try await target.reader.attachmentFile(target.info, of: target.message)
            let name = ReaderFormatting.safeFilename(target.info.filename)
            let copy = try await Task.detached(priority: .userInitiated) { () -> (URL, URL) in
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("attachment-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent(name)
                try FileManager.default.copyItem(at: source, to: file)
                return (folder, file)
            }.value
            folder = copy.0
            phase = .ready(copy.1)
        } catch {
            let detail = (error as? MailPortError)?.description ?? "Try again."
            phase = .failed("Couldn't open this attachment. \(detail)")
        }
    }

    static func riskText(_ risk: AttachmentRisk) -> String {
        switch risk {
        case .runsCode: "This file can run code."
        case .installer: "This file installs software."
        case .diskImage: "This disk image can contain apps."
        case .changesSettings: "This file can change your settings."
        case .opensLocation: "This file opens a web address or another file."
        }
    }
}

struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(_ url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

/// The system "Save to Files" picker, saving a copy of `url`.
struct FileExporter: UIViewControllerRepresentable {
    let url: URL
    let finished: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finished) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finished: () -> Void

        init(_ finished: @escaping () -> Void) { self.finished = finished }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished() }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished() }
    }
}
