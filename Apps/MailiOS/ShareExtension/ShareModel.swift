import Foundation
import Observation
import UniformTypeIdentifiers

/// The confirm sheet's state, and the reading of what the host app shared.
@MainActor @Observable
final class ShareModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var phase = Phase.loading
    private(set) var fileCount = 0
    private(set) var linkCount = 0
    private(set) var hasText = false
    private(set) var skipped = 0
    var to = ""
    var subject = ""

    @ObservationIgnored var onFinish: (URL?) -> Void = { _ in }
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored private let items: [NSExtensionItem]
    @ObservationIgnored private let store: SharePayloadStore?
    @ObservationIgnored private let id = SharePayloadStore.makeID()
    @ObservationIgnored private var pieces: [SharedPiece] = []
    @ObservationIgnored private var files: [SharePayload.File] = []
    @ObservationIgnored private var body: String?

    init(items: [NSExtensionItem], store: SharePayloadStore?) {
        self.items = items
        self.store = store
    }

    var isReady: Bool { phase == .ready }

    var summary: String {
        var parts: [String] = []
        if fileCount > 0 { parts.append(fileCount == 1 ? "1 file" : "\(fileCount) files") }
        if linkCount > 0 { parts.append(linkCount == 1 ? "1 link" : "\(linkCount) links") }
        if hasText { parts.append("Text") }
        return parts.joined(separator: ", ")
    }

    /// Reads every attachment. Files are copied straight into the App Group, never held in memory.
    func load() async {
        guard let store else {
            phase = .failed("Mail isn't set up to receive shares yet. Open OpenHuman Mail once and try again.")
            return
        }
        do { try store.begin(id: id) } catch {
            phase = .failed("Couldn't prepare the draft.")
            return
        }
        let title = items.compactMap { $0.attributedTitle?.string ?? $0.attributedContentText?.string }.first
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            do {
                if let read = try await Self.read(provider, id: id, store: store, existing: files) {
                    pieces.append(read.piece)
                    if let staged = read.staged { files.append(staged) }
                }
            } catch {
                skipped += 1
            }
        }
        let text = ShareDraft.subjectAndBody(pieces: pieces, title: title)
        subject = text.subject ?? ""
        body = text.body
        fileCount = files.count
        linkCount = pieces.filter { if case .link = $0 { true } else { false } }.count
        hasText = pieces.contains { if case .text = $0 { true } else { false } }
        phase = pieces.isEmpty ? .failed("Nothing here can be sent in a message.") : .ready
    }

    func send() {
        guard let store, isReady else { return }
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = SharePayload(id: id, createdAt: Date(), to: ShareDraft.recipients(from: to),
                                   subject: trimmed.isEmpty ? nil : trimmed, body: body, files: files, skippedCount: skipped)
        do {
            try store.write(payload)
            onFinish(ShareLink.url(for: id))
        } catch {
            store.delete(id)
            phase = .failed("Couldn't save the draft.")
        }
    }

    func cancel() {
        store?.delete(id)
        onCancel()
    }

    // MARK: Reading one attachment

    private static func read(_ provider: NSItemProvider, id: String, store: SharePayloadStore,
                             existing: [SharePayload.File]) async throws -> (piece: SharedPiece, staged: SharePayload.File?)? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let url = try await loadURL(provider, type: UTType.fileURL)
            let staged = try store.stage(url, in: id, existing: existing)
            return (.file(store.directory(for: id).appendingPathComponent(staged.name), name: staged.name), staged)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let url = try await loadURL(provider, type: UTType.url)
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return (.link(url), nil)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            return try await loadText(provider).map { (SharedPiece.text($0), nil) }
        }
        guard let type = provider.registeredTypeIdentifiers.compactMap({ UTType($0) }).first(where: { $0.conforms(to: .data) })
        else { return nil }
        let staged = try await stageRepresentation(of: provider, type: type, id: id, store: store, existing: existing)
        return (.file(store.directory(for: id).appendingPathComponent(staged.name), name: staged.name), staged)
    }

    private static func loadURL(_ provider: NSItemProvider, type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let text = item as? String, let url = URL(string: text) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: error ?? SharePayloadError.unreadable)
                }
            }
        }
    }

    private static func loadText(_ provider: NSItemProvider) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, error in
                if let text = item as? String {
                    continuation.resume(returning: text)
                } else if let data = item as? Data {
                    continuation.resume(returning: String(data: data, encoding: .utf8))
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// The temporary file the system makes for a representation is valid only inside the completion, so it is copied there
    private static func stageRepresentation(of provider: NSItemProvider, type: UTType, id: String, store: SharePayloadStore,
                                            existing: [SharePayload.File]) async throws -> SharePayload.File {
        let suggested = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? SharePayloadError.unreadable)
                    return
                }
                var name = url.lastPathComponent
                if let suggested, !suggested.isEmpty {
                    let ext = type.preferredFilenameExtension.map { "." + $0 } ?? ""
                    name = suggested.lowercased().hasSuffix(ext.lowercased()) || ext.isEmpty ? suggested : suggested + ext
                }
                do {
                    continuation.resume(returning: try store.stage(url, suggestedName: name, in: id, existing: existing))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
