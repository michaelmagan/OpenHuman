import Foundation
import OpenHumanCore
import OpenHumanStore

// Keeps the bytes of attachments that came with a draft written elsewhere, so each autosave does not download them
// from Gmail again. Entries describe one Gmail message: they are valid only while the draft still points at it.
struct DraftRemoteCache: Sendable {
    static let folderName = ".remote"
    static let manifestName = "manifest.json"

    struct Key: Codable, Hashable, Sendable {
        var filename: String
        var mimeType: String
        var contentID: String?
        var isInline: Bool
        var position: Int
        // "<Gmail message id>/<part id>" when the attachment knows its Gmail part; the position is then 0, so the key
        // stays the same when an attachment before it is removed
        var part: String?

        init(filename: String, mimeType: String, contentID: String?, isInline: Bool, position: Int,
             part: String? = nil) {
            self.filename = filename
            self.mimeType = mimeType.lowercased()
            self.contentID = contentID
            self.isInline = isInline
            self.position = position
            self.part = part
        }
    }

    struct Entry: Codable, Hashable, Sendable {
        var key: Key
        var file: String
    }

    struct Manifest: Codable, Hashable, Sendable {
        var messageID: String
        var entries: [Entry]
    }

    let folder: URL

    // The folder sits inside the draft's own directory, which the store removes when the draft is discarded or sent
    init?(draftsDirectory: URL, draft: DraftID) {
        let uuid = draft.rawValue
        guard !uuid.isEmpty, uuid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            return nil
        }
        folder = draftsDirectory.appendingPathComponent(uuid, isDirectory: true)
            .appendingPathComponent(Self.folderName, isDirectory: true)
    }

    var manifestURL: URL { folder.appendingPathComponent(Self.manifestName) }

    func manifest() -> Manifest? {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    // All the bytes for `keys`, or nil when any is missing or the entries describe another Gmail message
    func data(for keys: Set<Key>, messageID: String) -> [Key: Data]? {
        guard !keys.isEmpty, let manifest = manifest(), manifest.messageID == messageID else { return nil }
        let files = Dictionary(manifest.entries.map { ($0.key, $0.file) }, uniquingKeysWith: { _, last in last })
        var out: [Key: Data] = [:]
        for key in keys {
            guard let name = files[key], Self.isSafeName(name),
                  let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
            out[key] = data
        }
        return out
    }

    // Starts entries for `messageID`; entries for any other message are dropped first
    func begin(messageID: String) {
        if manifest()?.messageID == messageID { return }
        clear()
        try? write(Manifest(messageID: messageID, entries: []))
    }

    func save(_ data: Data, for key: Key, messageID: String) {
        guard var manifest = manifest(), manifest.messageID == messageID else { return }
        let previous = manifest.entries.first { $0.key == key }?.file
        let name = "\(UUID().uuidString).bin"
        do {
            try Self.writeFile(data, to: folder.appendingPathComponent(name))
            manifest.entries.removeAll { $0.key == key }
            manifest.entries.append(Entry(key: key, file: name))
            try write(manifest)
        } catch {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            return
        }
        if let previous, Self.isSafeName(previous) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(previous)) }
    }

    // After an upload built from `source`, Gmail holds the same bytes under `uploaded`; entries no longer used go
    func restamp(from source: String, to uploaded: String, keeping keys: Set<Key>) {
        guard var manifest = manifest(), manifest.messageID == source else { return }
        let dropped = manifest.entries.filter { !keys.contains($0.key) }
        manifest.entries.removeAll { !keys.contains($0.key) }
        manifest.messageID = uploaded
        guard (try? write(manifest)) != nil else {
            clear()
            return
        }
        for entry in dropped where Self.isSafeName(entry.file) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(entry.file))
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ manifest: Manifest) throws {
        try Self.writeFile(try JSONEncoder().encode(manifest), to: manifestURL)
    }

    static func writeFile(_ data: Data, to file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && name != manifestName
    }
}
