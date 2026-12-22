import Foundation
import MailModel
import MailRender
import OpenHumanCore

public struct ComposeTiming: Sendable {
    public var autosaveDelay: Duration
    public var discardWindow: Duration
    // How long typing pauses before the body is read from the editor; saving, sending and AI read it at once
    public var bodySyncDelay: Duration
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Duration) async throws -> Void
    /// The wait for a held send's undo window to end; `sleep` when nil
    public var sendWait: (@Sendable (Duration) async throws -> Void)?

    public init(autosaveDelay: Duration = .seconds(1), discardWindow: Duration = .seconds(6),
                bodySyncDelay: Duration = .milliseconds(250),
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                sendWait: (@Sendable (Duration) async throws -> Void)? = nil) {
        self.autosaveDelay = autosaveDelay
        self.discardWindow = discardWindow
        self.bodySyncDelay = bodySyncDelay
        self.now = now
        self.sleep = sleep
        self.sendWait = sendWait
    }

    func sleepUntilSend(_ duration: Duration) async throws {
        try await (sendWait ?? sleep)(duration)
    }
}

public struct DraftRecoveryRecord: Codable, Hashable, Sendable {
    public var draftID: String
    public var version: Int
    public var document: RichTextDocument
    public var quotedText: String
    public var includeSignature: Bool
    // Set for text kept as a new draft that is not stored yet; `draftID` is then the composer's own id
    public var kept: KeptDraftText?

    public init(draftID: String, version: Int, document: RichTextDocument, quotedText: String, includeSignature: Bool,
                kept: KeptDraftText? = nil) {
        self.draftID = draftID
        self.version = version
        self.document = document
        self.quotedText = quotedText
        self.includeSignature = includeSignature
        self.kept = kept
    }
}

/// Text a composer kept as a new draft after its stored draft was sent or deleted, held until that new draft is
/// stored: everything needed to store it as a draft without the composer.
public struct KeptDraftText: Codable, Hashable, Sendable {
    public var account: AccountID
    // Why: account ids are reused once an account is removed. The text is stored only in an account with this address
    public var accountEmail: String?
    public var mode: DraftMode
    public var replyTo: MessageKey?
    public var replyToGmailMessageID: GmailMessageID?
    public var fields: DraftFields

    public init(account: AccountID, accountEmail: String?, mode: DraftMode, replyTo: MessageKey?,
                replyToGmailMessageID: GmailMessageID?, fields: DraftFields) {
        self.account = account
        self.accountEmail = accountEmail
        self.mode = mode
        self.replyTo = replyTo
        self.replyToGmailMessageID = replyToGmailMessageID
        self.fields = fields
    }

    // Stored as a whole message: it already holds its quote and forwarded files
    public var input: DraftInput {
        DraftInput(account: account, mode: mode, replyTo: replyTo, content: fields, carriesQuote: true,
                   replyToGmailMessageID: replyToGmailMessageID)
    }

    // The same text outside its conversation, for when the message it answered is gone
    public var unthreadedInput: DraftInput {
        DraftInput(account: account, mode: .new, replyTo: nil, content: fields, carriesQuote: true,
                   replyToGmailMessageID: nil)
    }

    /// Whether `candidate` is the account this text was written in. A record without an address never matches.
    public func belongs(to candidate: Account) -> Bool {
        guard candidate.id == account, let accountEmail, !accountEmail.isEmpty else { return false }
        return candidate.email.caseInsensitiveCompare(accountEmail) == .orderedSame
    }
}

public protocol DraftRecoveryStoring: Sendable {
    func save(_ record: DraftRecoveryRecord)
    func load(_ draft: DraftKey, version: Int) -> DraftRecoveryRecord?
    func remove(_ draft: DraftKey)
    /// Every record of kept text not stored as a draft yet.
    func keptRecords() -> [DraftRecoveryRecord]
    /// Marks these draft folders as just changed, after saves and removals already started, so a sweep of unused
    /// folders by another Mail process gives them its full grace.
    func markInUse(_ folders: Set<String>)
    /// Returns once every save and removal started before the call is on disk.
    func waitForPendingWrites()
}

extension DraftRecoveryStoring {
    public func keptRecords() -> [DraftRecoveryRecord] { [] }
    public func markInUse(_ folders: Set<String>) {}
    public func waitForPendingWrites() {}
}

public final class InMemoryDraftRecovery: DraftRecoveryStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: DraftRecoveryRecord] = [:]

    public init() {}

    public func save(_ record: DraftRecoveryRecord) {
        lock.withLock { records[record.draftID] = record }
    }

    public func load(_ draft: DraftKey, version: Int) -> DraftRecoveryRecord? {
        lock.withLock {
            guard let record = records[draft.rawValue] else { return nil }
            guard record.version == version else {
                records[draft.rawValue] = nil
                return nil
            }
            return record
        }
    }

    public func remove(_ draft: DraftKey) {
        lock.withLock { records[draft.rawValue] = nil }
    }

    public func keptRecords() -> [DraftRecoveryRecord] {
        lock.withLock { records.values.filter { $0.kept != nil }.sorted { $0.draftID < $1.draftID } }
    }
}

public final class FileDraftRecovery: DraftRecoveryStoring, Sendable {
    public let directory: URL
    // Why: a save runs after every autosave; encoding and writing the file there would hold up typing. One queue for
    // every instance keeps the order, so a load after a save, from any instance, sees that save
    private static let queue = DispatchQueue(label: "openhuman.draft-recovery", qos: .utility)

    public init(directory: URL) {
        self.directory = directory
    }

    func url(_ draftID: String) -> URL? {
        guard !draftID.isEmpty, draftID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        return directory.appendingPathComponent(draftID, isDirectory: true).appendingPathComponent("draft.json")
    }

    /// Returns at once; the file is written in the background.
    public func save(_ record: DraftRecoveryRecord) {
        guard let url = url(record.draftID) else { return }
        Self.queue.async { Self.write(record, to: url) }
    }

    /// Waits for saves and removals already started.
    public func load(_ draft: DraftKey, version: Int) -> DraftRecoveryRecord? {
        guard let url = url(draft.rawValue) else { return nil }
        return Self.queue.sync {
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(DraftRecoveryRecord.self, from: data) else { return nil }
            guard record.version == version, record.draftID == draft.rawValue else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return record
        }
    }

    /// Also removes the draft's folder when nothing else is in it.
    public func remove(_ draft: DraftKey) {
        guard let url = url(draft.rawValue) else { return }
        Self.queue.async {
            try? FileManager.default.removeItem(at: url)
            // Why: the Store deletes the folder on its own thread when a draft is sent or discarded, and a save still
            // on this queue then creates it again. rmdir only removes an empty folder, so staged attachments stay
            _ = rmdir(url.deletingLastPathComponent().path)
        }
    }

    /// Waits for saves and removals already started.
    public func keptRecords() -> [DraftRecoveryRecord] {
        Self.queue.sync {
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
            return names.sorted().compactMap { name -> DraftRecoveryRecord? in
                guard let url = url(name), let data = try? Data(contentsOf: url),
                      let record = try? JSONDecoder().decode(DraftRecoveryRecord.self, from: data),
                      record.kept != nil, record.draftID == name else { return nil }
                return record
            }
        }
    }

    public func markInUse(_ folders: Set<String>) {
        let urls = folders.compactMap { url($0)?.deletingLastPathComponent() }
        guard !urls.isEmpty else { return }
        Self.queue.async {
            let now = Date()
            for folder in urls {
                // A folder not made yet has nothing to protect
                try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: folder.path)
            }
        }
    }

    /// Returns once every save and removal started before the call is on disk.
    public func waitForPendingWrites() {
        Self.queue.sync {}
    }

    private static func write(_ record: DraftRecoveryRecord, to url: URL) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let temp = url.deletingLastPathComponent().appendingPathComponent(".draft.json.tmp")
            try data.write(to: temp, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } catch {
            Log(.app).error("draft.json could not be written (\(String(describing: type(of: error))))")
        }
    }
}

public protocol AttachmentStaging: Sendable {
    func stage(_ file: URL, draft: String) throws -> DraftAttachmentInfo
    func fileURL(forLocalPath localPath: String) -> URL?
}

extension AttachmentStaging {
    public func fileURL(forLocalPath localPath: String) -> URL? { nil }
}

public struct DirectoryAttachmentStaging: AttachmentStaging {
    public let directory: URL
    public let relativePrefix: String

    public init(directory: URL, relativePrefix: String = "Drafts") {
        self.directory = directory
        self.relativePrefix = relativePrefix
    }

    public func stage(_ file: URL, draft: String) throws -> DraftAttachmentInfo {
        let fm = FileManager.default
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey, .nameKey])
        guard values.isDirectory != true else { throw MailPortError.unsupported("attaching a folder") }
        let folder = directory.appendingPathComponent(draft, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = Self.safeName(values.name ?? file.lastPathComponent)
        var target = folder.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: target.path) {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            target = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        try fm.copyItem(at: file, to: target)
        let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? values.fileSize ?? 0
        return DraftAttachmentInfo(localPath: "\(relativePrefix)/\(draft)/\(target.lastPathComponent)",
                                   filename: target.lastPathComponent, mimeType: Self.mimeType(for: target),
                                   size: size)
    }

    public func fileURL(forLocalPath localPath: String) -> URL? {
        let prefix = relativePrefix + "/"
        guard localPath.hasPrefix(prefix) else { return nil }
        let parts = localPath.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return directory.appendingPathComponent(String(parts[0]), isDirectory: true).appendingPathComponent(String(parts[1]))
    }

    static func safeName(_ name: String) -> String {
        let cleaned = name.unicodeScalars.map { $0 == "/" || $0 == ":" || $0.value < 0x20 ? "_" : String($0) }.joined()
        let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix(".") ? "attachment" + trimmed : trimmed
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "pdf": "application/pdf"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "heic": "image/heic"
        case "txt": "text/plain"
        case "csv": "text/csv"
        case "html", "htm": "text/html"
        case "zip": "application/zip"
        case "ics": "text/calendar"
        case "doc": "application/msword"
        case "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls": "application/vnd.ms-excel"
        case "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "ppt": "application/vnd.ms-powerpoint"
        case "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        default: "application/octet-stream"
        }
    }
}

public enum AttachmentLimits {
    public static let maxTotalBytes = 25 * 1024 * 1024
}
