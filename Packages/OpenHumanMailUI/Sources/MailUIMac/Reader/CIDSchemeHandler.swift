import AppKit
import MailModel
import MailRender
import WebKit

struct InlinePartSource: Sendable {
    /// The message's URL scope (`InlineParts.scope(for:)`); a URL with any other scope names another message's part
    let scope: String
    let attachments: [AttachmentInfo]
    let file: @Sendable (AttachmentInfo) async throws -> URL

    init(message: MessageKey, attachments: [AttachmentInfo], file: @escaping @Sendable (AttachmentInfo) async throws -> URL) {
        scope = InlineParts.scope(for: message)
        self.attachments = attachments
        self.file = file
    }

    func attachment(forContentID id: String) -> AttachmentInfo? {
        attachments.first { $0.contentID.map { InlineParts.matches($0, id) } ?? false }
    }

    /// The part a reader URL names, only when the URL carries this message's scope
    func attachment(for url: URL) -> AttachmentInfo? {
        guard let part = InlineParts.scopedPart(fromString: url.absoluteString), part.scope == scope else { return nil }
        return attachment(forContentID: part.contentID)
    }

    /// The Content-IDs of `attachments` that the HTML references, normalized so order and case do not matter
    static func servedIDs(_ attachments: [AttachmentInfo], referencedBy ids: [String]) -> Set<String> {
        let referenced = Set(ids.map { InlineParts.normalize($0).lowercased() })
        let listed = attachments.compactMap { $0.contentID.map { InlineParts.normalize($0).lowercased() } }
        return Set(listed.filter(referenced.contains))
    }
}

@MainActor
final class CIDSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let maxBytes = 25 * 1024 * 1024
    private var active: Set<ObjectIdentifier> = []
    private(set) var served = 0

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        guard let url = task.request.url, let source = (webView as? ReaderWebView)?.inlineParts,
              let attachment = source.attachment(for: url) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        active.insert(id)
        Task { [weak self] in
            let data: Data? = await Task.detached(priority: .userInitiated) {
                guard let file = try? await source.file(attachment) else { return nil }
                guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count <= Self.maxBytes else { return nil }
                return data
            }.value
            guard let self, self.active.remove(id) != nil else { return }
            guard let data, let mime = Self.imageType(of: data) else {
                task.didFailWithError(URLError(.cannotDecodeContentData))
                return
            }
            task.didReceive(Self.response(url: url, mime: mime, length: data.count))
            task.didReceive(data)
            task.didFinish()
            self.served += 1
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(task))
    }

    // Why: the scoped URL already keeps messages apart; no-store also keeps WebKit from reusing a picture after the
    // message's part list changes, so every load asks this handler again
    nonisolated static func response(url: URL, mime: String, length: Int) -> URLResponse {
        let headers = ["Content-Type": mime, "Content-Length": String(length), "Cache-Control": "no-store"]
        return HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: url, mimeType: mime, expectedContentLength: length, textEncodingName: nil)
    }

    nonisolated static func imageType(of data: Data) -> String? {
        let b = [UInt8](data.prefix(12))
        if b.count >= 8, b[0..<8].elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if b.count >= 3, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "image/jpeg" }
        if b.count >= 6, b[0..<6].elementsEqual(Array("GIF87a".utf8)) || b[0..<6].elementsEqual(Array("GIF89a".utf8)) {
            return "image/gif"
        }
        if b.count >= 12, b[0..<4].elementsEqual(Array("RIFF".utf8)), b[8..<12].elementsEqual(Array("WEBP".utf8)) {
            return "image/webp"
        }
        return nil
    }
}
