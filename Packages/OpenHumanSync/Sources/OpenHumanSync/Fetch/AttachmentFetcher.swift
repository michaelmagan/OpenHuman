import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

public struct AttachmentFetcher: Sendable {
    public static let maxBytes = 30 * 1024 * 1024

    public enum Failure: Error, Equatable, Sendable {
        case notFound
        case tooLarge(Int)
        case noContent
    }

    public let account: AccountID
    let store: any SyncStore
    let api: any GmailAPI
    let directory: URL
    let log = Log(.sync)

    public init(account: AccountID, store: any SyncStore, api: any GmailAPI, storeDirectory: URL) {
        self.account = account
        self.store = store
        self.api = api
        self.directory = storeDirectory
    }

    public func attachmentFile(message: GmailMessageID, attachment aid: Int64,
                               priority: RequestPriority = .interactive) async throws -> URL {
        guard let stored = try store.message(account: account, gmailMessageID: message),
              let item = stored.attachments.first(where: { $0.id == aid }) else { throw Failure.notFound }
        if let cached = item.localFileURL, FileManager.default.fileExists(atPath: cached.path) { return cached }
        guard item.size <= Self.maxBytes else { throw Failure.tooLarge(item.size) }

        let data: Data
        if let storedID = item.gmailAttachmentID, !storedID.isEmpty,
           let direct = try await storedAttachment(message: message, attachmentID: storedID, aid: aid) {
            data = direct
        } else {
            data = try await fromFullMessage(message: message, partID: item.partID, priority: priority)
        }
        guard data.count <= Self.maxBytes else { throw Failure.tooLarge(data.count) }

        let relative = Self.relativePath(account: account, message: message, partID: item.partID,
                                         filename: item.filename)
        let file = directory.appendingPathComponent(relative)
        try Self.write(data, to: file)
        try store.setAttachmentDownloaded(aid: aid, relativePath: relative)
        log.notice("account \(account.rawValue): attachment \(aid) cached (\(data.count) bytes)")
        return file
    }

    // Why: the attachment ID stored at body time usually still works, which saves a full messages.get; Gmail may
    // reissue it, so a 404 or 400 falls back to reading a fresh ID from the message
    private func storedAttachment(message: GmailMessageID, attachmentID: String, aid: Int64) async throws -> Data? {
        do {
            return try await api.getAttachment(messageID: message.rawValue, attachmentID: attachmentID)
        } catch GmailError.notFound, GmailError.badRequest {
            log.info("account \(account.rawValue): attachment \(aid) stored ID refused, reading the message")
            return nil
        }
    }

    private func fromFullMessage(message: GmailMessageID, partID: String, priority: RequestPriority) async throws -> Data {
        let full: GmailMessage
        do {
            full = try await api.getMessage(id: message.rawValue, format: .full, metadataHeaders: [], priority: priority)
        } catch GmailError.notFound {
            throw Failure.notFound
        }
        guard let part = full.payload.flatMap({ Self.part(partID, in: $0) }) else { throw Failure.notFound }
        if let attachmentID = part.body?.attachmentId {
            if let declared = part.body?.size, declared > Self.maxBytes { throw Failure.tooLarge(declared) }
            do {
                return try await api.getAttachment(messageID: message.rawValue, attachmentID: attachmentID)
            } catch GmailError.notFound {
                throw Failure.notFound
            }
        }
        if let inline = part.body?.data, let decoded = Base64URL.decode(inline) { return decoded }
        throw Failure.noContent
    }

    static func relativePath(account: AccountID, message: GmailMessageID, partID: String, filename: String) -> String {
        ["Attachments", String(account.rawValue), safeComponent(message.rawValue, fallback: "message"),
         safeComponent(partID, fallback: "part"), StoreLocation.sanitizedFilename(filename, partID: partID)]
            .joined(separator: "/")
    }

    static func safeComponent(_ raw: String, fallback: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(raw.utf8.count, 64))
        for byte in raw.utf8 {
            let ok = (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
            guard ok else { continue }
            if bytes.isEmpty, byte == UInt8(ascii: ".") { continue }
            bytes.append(byte)
            if bytes.count == 64 { break }
        }
        return bytes.isEmpty ? fallback : String(decoding: bytes, as: UTF8.self)
    }

    static func part(_ id: String, in root: GmailMessagePart) -> GmailMessagePart? {
        if root.partId == id { return root }
        for child in root.parts ?? [] {
            if let found = part(id, in: child) { return found }
        }
        return nil
    }

    static func write(_ data: Data, to file: URL) throws {
        let fm = FileManager.default
        let folder = file.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try setQuarantine(on: file)
    }

    static func setQuarantine(on file: URL, now: Date = Date()) throws {
        #if os(macOS)
        try FileQuarantine.write(FileQuarantine.value(now: now), to: file)
        #endif
    }
}
