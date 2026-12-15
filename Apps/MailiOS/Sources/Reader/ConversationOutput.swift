import MailFeatures
import MailModel
import SwiftUI
import UIKit

/// What a conversation turns into when it leaves the app: .eml files, a PDF, a printout, a link.
@MainActor
enum ConversationOutput {
    enum Failure: Error { case unavailable }

    /// One .eml per message, or just `message` when it is given, in a new temporary folder.
    static func emlFiles(for thread: ThreadKey, message: MessageKey? = nil,
                         phone: PhoneMail) async throws -> (folder: URL, files: [URL]) {
        let writer = ThreadEMLDragWriter(data: phone.environment.data)
        let files: [(name: String, data: Data)]
        if let message {
            files = [try await writer.file(for: message, in: thread)]
        } else {
            files = try await writer.files(for: thread).files
        }
        guard !files.isEmpty else { throw Failure.unavailable }
        let folder = temporaryFolder()
        var urls: [URL] = []
        for file in files {
            let url = folder.appendingPathComponent(file.name)
            try file.data.write(to: url, options: .atomic)
            urls.append(url)
        }
        return (folder, urls)
    }

    static func pdfFile(for thread: ThreadKey, phone: PhoneMail) async throws -> (folder: URL, file: URL) {
        guard let document = await ConversationPrint.document(for: thread, data: phone.environment.data) else {
            throw Failure.unavailable
        }
        let data = pdf(from: document)
        let folder = temporaryFolder()
        let title = ReaderFormatting.safeFilename(document.title.isEmpty ? "Conversation" : document.title)
        let name = String(title.prefix(120)) + ".pdf"
        let url = folder.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return (folder, url)
    }

    static func print(_ thread: ThreadKey, phone: PhoneMail) async {
        guard let document = await ConversationPrint.document(for: thread, data: phone.environment.data) else {
            phone.notices.post("Couldn't print this conversation", style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = document.title.isEmpty ? "Conversation" : document.title
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info
        controller.printFormatter = UIMarkupTextPrintFormatter(markupText: document.html)
        controller.present(animated: true)
    }

    static func link(for thread: ThreadKey, phone: PhoneMail) -> URL? {
        let accounts = phone.router.accounts.map(\.account)
        return SpotlightIdentifier.deepLink(for: SpotlightIdentifier.make(thread), accounts: accounts)
    }

    static func copyLink(_ thread: ThreadKey, phone: PhoneMail) {
        guard let url = link(for: thread, phone: phone) else {
            phone.notices.post("Couldn't make a link", style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        UIPasteboard.general.url = url
        phone.notices.post("Link copied", style: .info, duration: NoticeCenter.infoDuration)
    }

    static func pdf(from document: ConversationPrintDocument) -> Data {
        let renderer = LetterPageRenderer()
        renderer.addPrintFormatter(UIMarkupTextPrintFormatter(markupText: document.html), startingAtPageAt: 0)
        let paper = renderer.paperRect
        let output = NSMutableData()
        UIGraphicsBeginPDFContextToData(output, paper, [kCGPDFContextTitle as String: document.title])
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: renderer.numberOfPages))
        let bounds = UIGraphicsGetPDFContextBounds()
        for page in 0..<renderer.numberOfPages {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: page, in: bounds)
        }
        UIGraphicsEndPDFContext()
        return output as Data
    }

    private static func temporaryFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

private final class LetterPageRenderer: UIPrintPageRenderer {
    override var paperRect: CGRect { CGRect(x: 0, y: 0, width: 612, height: 792) }
    override var printableRect: CGRect { paperRect.insetBy(dx: 36, dy: 36) }
}

/// Builds what `request` shares, then hands it to the system share sheet.
struct ShareSheet: View {
    let phone: PhoneMail
    let request: PhoneShareRequest

    private enum Phase {
        case preparing
        case ready([Any])
        case failed
    }

    @State private var phase: Phase = .preparing
    @State private var folder: URL?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    var body: some View {
        Group {
            switch phase {
            case .preparing:
                VStack(spacing: theme.tokens.space3) {
                    ProgressView().tint(theme.textSecondary)
                    Text("Preparing").font(theme.snippet).foregroundStyle(theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
            case .ready(let items):
                ActivityView(items: items) { dismiss() }
                    .ignoresSafeArea()
            case .failed:
                VStack(spacing: theme.tokens.space4) {
                    ReaderNotice(text: "Couldn't prepare this to share.")
                    Button("Close") { dismiss() }
                        .font(theme.bodyStrong)
                        .foregroundStyle(theme.textLink)
                }
                .padding(theme.tokens.space4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(theme.window.ignoresSafeArea())
        .task { await prepare() }
        .onDisappear { if let folder { try? FileManager.default.removeItem(at: folder) } }
    }

    private func prepare() async {
        do {
            switch request.kind {
            case .eml:
                let result = try await ConversationOutput.emlFiles(for: request.thread, message: request.message, phone: phone)
                folder = result.folder
                phase = .ready(result.files)
            case .pdf:
                let result = try await ConversationOutput.pdfFile(for: request.thread, phone: phone)
                folder = result.folder
                phase = .ready([result.file])
            case .link:
                guard let url = ConversationOutput.link(for: request.thread, phone: phone) else { throw ConversationOutput.Failure.unavailable }
                phase = .ready([url])
            }
        } catch {
            phase = .failed
        }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    let finished: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in finished() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
