import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import OpenHumanStore

/// Snippets and their files. A snippet record names its files by content hash; each file travels in a record of its
/// own, keyed by the hash, which the sync layer sends as a CloudKit asset when it is large. The same bytes under the
/// same hash are one record however many snippets use them. The use counter stays on the device.
public struct SnippetsAdapter: CloudAdapter {
    public static let snippetType = CloudRecordType("Snippet", policy: .perField)
    public static let fileType = CloudRecordType("SnippetFile", policy: .lastWriterWins)
    static let snippetPrefix = "snippet."
    static let filePrefix = "file."

    private let store: MailStore

    public init(store: MailStore) {
        self.store = store
    }

    public var recordTypes: [CloudRecordType] { [Self.snippetType, Self.fileType] }

    public func owns(_ id: CloudRecordID) -> Bool {
        id.name.hasPrefix(Self.snippetPrefix) || id.name.hasPrefix(Self.filePrefix)
    }

    public func typeName(for id: CloudRecordID) -> String {
        id.name.hasPrefix(Self.filePrefix) ? Self.fileType.name : Self.snippetType.name
    }

    public func modifiedAt(_ id: CloudRecordID) async -> Date? {
        guard let syncID = RecordNames.syncID(id, prefix: Self.snippetPrefix) else { return nil }
        return try? store.updatedAt(snippetSyncID: syncID)
    }

    public func snapshot() async throws -> [CloudRecordID: [String: CloudValue]] {
        let accounts = try AccountLookup(store: store)
        let syncIDs = try store.snippetSyncIDs()
        var out: [CloudRecordID: [String: CloudValue]] = [:]
        for snippet in try store.snippets(account: nil) {
            guard let syncID = syncIDs[snippet.id], let zone = accounts.zone(for: snippet.accountID) else { continue }
            var values: [String: CloudValue] = ["name": .string(snippet.name), "body": .string(snippet.bodyHTML),
                                                "variables": .array(snippet.variables.map(Self.encode)),
                                                "to": .array(snippet.to.map(Self.encode)), "cc": .array(snippet.cc.map(Self.encode)),
                                                "bcc": .array(snippet.bcc.map(Self.encode)),
                                                "files": .array(snippet.attachments.map(Self.encode))]
            if let account = snippet.accountID, let email = accounts.emailByID[account] { values["account"] = .string(email) }
            if let shortcut = snippet.shortcut { values["shortcut"] = .string(shortcut) }
            if let subject = snippet.subject { values["subject"] = .string(subject) }
            out[CloudRecordID(zone: zone, name: RecordNames.make(Self.snippetPrefix, syncID))] = values
            for file in snippet.attachments {
                let id = CloudRecordID(zone: .app, name: RecordNames.make(Self.filePrefix, file.contentHash))
                out[id] = ["size": .int(Int64(file.size))]
            }
        }
        return out
    }

    public func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool {
        // Files are named by content and are never deleted; only snippets are
        guard id.name.hasPrefix(Self.snippetPrefix) else { return false }
        guard let email = last.string("account") else { return true }
        guard let accounts = try? AccountLookup(store: store) else { return false }
        return accounts.idByEmail[email.lowercased()] != nil
    }

    public func prepareUpload(_ id: CloudRecordID, values: [String: CloudValue],
                              existing: [String: CloudValue]?) async throws -> [String: CloudValue] {
        if id.name.hasPrefix(Self.snippetPrefix) { return keepFilesMissingHere(values, existing: existing) }
        guard id.name.hasPrefix(Self.filePrefix), values["data"] == nil,
              let hash = RecordNames.syncID(id, prefix: Self.filePrefix) else { return values }
        var out = values
        guard let data = try localFile(hash: hash) else { throw CloudAdapterError.malformedRecord(id.name) }
        out["data"] = .data(data)
        return out
    }

    // Why: a file this device never received was not shown here, so leaving it out is not the user removing it
    private func keepFilesMissingHere(_ values: [String: CloudValue], existing: [String: CloudValue]?) -> [String: CloudValue] {
        guard case .array(let sending)? = values["files"], case .array(let held)? = existing?["files"] else { return values }
        let hashes = Set(sending.compactMap { Self.attachment($0)?.contentHash })
        var files = sending
        for item in held {
            guard let file = Self.attachment(item), !hashes.contains(file.contentHash), !hasLocalFile(file) else { continue }
            files.append(item)
        }
        var out = values
        out["files"] = .array(files)
        return out
    }

    private func hasLocalFile(_ file: SnippetAttachment) -> Bool {
        guard let url = store.location.snippetFileURL(file) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult {
        if id.name.hasPrefix(Self.filePrefix) {
            // The bytes stay in the engine until a snippet that uses them is applied
            return ApplyResult(.ignored)
        }
        guard let syncID = RecordNames.syncID(id, prefix: Self.snippetPrefix) else { throw CloudAdapterError.malformedRecord(id.name) }
        guard let values else {
            if let local = try store.snippetID(syncID: syncID) { try store.deleteSnippet(id: local) }
            return ApplyResult(.applied)
        }
        guard let name = values.string("name"), let body = values.string("body") else {
            throw CloudAdapterError.malformedRecord(id.name)
        }
        var account: AccountID?
        if let email = values.string("account") {
            guard let local = try AccountLookup(store: store).idByEmail[email.lowercased()] else { return ApplyResult(.deferred) }
            account = local
        }
        // A file whose bytes have not arrived is left out for now; the text is applied and the file follows later
        var attachments: [SnippetAttachment] = []
        var missing = false
        if case .array(let files)? = values["files"] {
            for file in files {
                guard let reference = Self.attachment(file) else { throw CloudAdapterError.malformedRecord(id.name) }
                if try await ensureFile(reference, context: context) {
                    attachments.append(reference)
                } else {
                    missing = true
                }
            }
        }
        let localID = try store.snippetID(syncID: syncID)
        let current = try localID.flatMap { id in try store.snippets(account: nil).first { $0.id == id } }
        let item = SnippetItem(id: localID ?? syncID, accountID: account, name: name, shortcut: values.string("shortcut"),
                               subject: values.string("subject"), bodyHTML: body,
                               variables: Self.list(values["variables"], Self.variable),
                               useCount: current?.useCount ?? 0, to: Self.list(values["to"], Self.address),
                               cc: Self.list(values["cc"], Self.address), bcc: Self.list(values["bcc"], Self.address),
                               attachments: attachments)
        // Why: a snippet waiting for a file is applied again on every pass; an unchanged write would wake the scan
        if current != item { try store.upsertSnippet(item) }
        return ApplyResult(.applied, retry: missing)
    }

    // MARK: Files

    private func localFile(hash: String) throws -> Data? {
        for snippet in try store.snippets(account: nil) {
            for file in snippet.attachments where file.contentHash == hash {
                if let url = store.location.snippetFileURL(file), let data = try? Data(contentsOf: url) { return data }
            }
        }
        return nil
    }

    // True once the file is in the store. Takes the bytes from the engine when this device lacks them.
    private func ensureFile(_ reference: SnippetAttachment, context: AdapterContext) async throws -> Bool {
        if let url = store.location.snippetFileURL(reference), FileManager.default.fileExists(atPath: url.path) { return true }
        let id = CloudRecordID(zone: .app, name: RecordNames.make(Self.filePrefix, reference.contentHash))
        guard let values = await context.engineValues(id), case .data(let bytes)? = values["data"] else { return false }
        let stored = try store.storeSnippetAttachment(data: bytes, filename: reference.filename, mimeType: reference.mimeType)
        // A file whose bytes do not match its name is not stored under that name; it counts as missing
        return stored.contentHash == reference.contentHash
    }

    // MARK: Encoding

    private static func encode(_ variable: SnippetVariable) -> CloudValue {
        var fields: [String: CloudValue] = ["n": .string(variable.name)]
        if let value = variable.defaultValue { fields["d"] = .string(value) }
        return .object(fields)
    }

    private static func variable(_ value: CloudValue) -> SnippetVariable? {
        guard case .object(let fields) = value, let name = fields.string("n") else { return nil }
        return SnippetVariable(name: name, defaultValue: fields.string("d"))
    }

    private static func encode(_ address: EmailAddress) -> CloudValue {
        var fields: [String: CloudValue] = ["e": .string(address.email)]
        if let name = address.name { fields["n"] = .string(name) }
        return .object(fields)
    }

    private static func address(_ value: CloudValue) -> EmailAddress? {
        guard case .object(let fields) = value, let email = fields.string("e") else { return nil }
        return EmailAddress(name: fields.string("n"), email: email)
    }

    private static func encode(_ file: SnippetAttachment) -> CloudValue {
        .object(["h": .string(file.contentHash), "n": .string(file.filename), "m": .string(file.mimeType),
                 "s": .int(Int64(file.size))])
    }

    private static func attachment(_ value: CloudValue) -> SnippetAttachment? {
        guard case .object(let fields) = value, let hash = fields.string("h"), let name = fields.string("n"),
              let mime = fields.string("m"), let size = fields.int("s") else { return nil }
        return SnippetAttachment(contentHash: hash, filename: name, mimeType: mime, size: size)
    }

    private static func list<T>(_ value: CloudValue?, _ decode: (CloudValue) -> T?) -> [T] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap(decode)
    }
}
