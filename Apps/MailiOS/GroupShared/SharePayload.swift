import Foundation

/// What the share extension hands to the app: the files, text and links someone shared, and the address and
/// subject typed in the extension. It lives in the App Group until the app opens a draft from it.
struct SharePayload: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct File: Codable, Equatable, Sendable {
        var name: String
        var size: Int
    }

    var version = SharePayload.currentVersion
    var id: String
    var createdAt: Date
    var to: [String] = []
    var subject: String?
    var body: String?
    var files: [File] = []
    /// Items that were left out (too many, or over the size limit)
    var skippedCount = 0
}

/// The link the extension opens: `openhuman://compose?share=<id>`
enum ShareLink {
    static func url(for id: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "openhuman"
        parts.host = "compose"
        parts.queryItems = [URLQueryItem(name: "share", value: id)]
        return parts.url
    }

    /// The payload id of a share link, or nil for any other link. A malformed id is nil too.
    static func shareID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "openhuman", url.host?.lowercased() == "compose",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "share" })?.value,
              SharePayloadStore.isValid(id: id) else { return nil }
        return id.uppercased()
    }
}

enum SharePayloadError: Error, Equatable {
    case invalidID
    case tooLarge
    case tooManyFiles
    case unreadable
}

/// The `shares/<id>/` folders of the App Group: `payload.json` and the shared files beside it.
struct SharePayloadStore: Sendable {
    static let maxFiles = 20
    static let maxTotalBytes = 25 * 1024 * 1024
    static let maxBodyBytes = 32 * 1024
    static let lifetime: TimeInterval = 24 * 60 * 60
    static let payloadName = "payload.json"

    let root: URL

    init(root: URL) { self.root = root }

    static func appGroup(identifier: String = AppGroup.identifier()) -> SharePayloadStore? {
        AppGroup.containerURL(identifier: identifier).map {
            SharePayloadStore(root: $0.appendingPathComponent("shares", isDirectory: true))
        }
    }

    static func isValid(id: String) -> Bool { UUID(uuidString: id) != nil }

    static func makeID() -> String { UUID().uuidString }

    func directory(for id: String) -> URL { root.appendingPathComponent(id.uppercased(), isDirectory: true) }

    func begin(id: String) throws {
        guard Self.isValid(id: id) else { throw SharePayloadError.invalidID }
        try FileManager.default.createDirectory(at: directory(for: id), withIntermediateDirectories: true,
                                                attributes: SharedFileProtection.attributes)
    }

    /// Copies one shared file into the payload folder and returns its entry. The name is made safe and unique.
    func stage(_ source: URL, suggestedName: String? = nil, in id: String, existing: [SharePayload.File]) throws
        -> SharePayload.File {
        guard Self.isValid(id: id) else { throw SharePayloadError.invalidID }
        guard existing.count < Self.maxFiles else { throw SharePayloadError.tooManyFiles }
        let manager = FileManager.default
        let attributes = try? manager.attributesOfItem(atPath: source.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue else { throw SharePayloadError.unreadable }
        guard existing.reduce(size, { $0 + $1.size }) <= Self.maxTotalBytes else { throw SharePayloadError.tooLarge }
        let name = Self.uniqueName(Self.safeName(suggestedName ?? source.lastPathComponent), among: existing.map(\.name))
        let target = directory(for: id).appendingPathComponent(name)
        try manager.copyItem(at: source, to: target)
        try? manager.setAttributes(SharedFileProtection.attributes, ofItemAtPath: target.path)
        return SharePayload.File(name: name, size: size)
    }

    func write(_ payload: SharePayload) throws {
        guard Self.isValid(id: payload.id) else { throw SharePayloadError.invalidID }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        try data.write(to: directory(for: payload.id).appendingPathComponent(Self.payloadName),
                       options: SharedFileProtection.writeOptions)
    }

    struct Loaded: Equatable, Sendable {
        var payload: SharePayload
        var files: [URL]
    }

    /// The payload and the URLs of the files that are still there. Nil when it is missing, unreadable, from a newer
    /// version, or older than its lifetime.
    func load(_ id: String, now: Date = Date()) -> Loaded? {
        guard Self.isValid(id: id) else { return nil }
        let folder = directory(for: id)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.payloadName)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(SharePayload.self, from: data), payload.version == SharePayload.currentVersion,
              payload.id.uppercased() == id.uppercased(), now.timeIntervalSince(payload.createdAt) < Self.lifetime else { return nil }
        // Why: the payload names its files, and a name with a path in it must never leave the folder
        let files = payload.files.map(\.name).filter { Self.safeName($0) == $0 }.map { folder.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return Loaded(payload: payload, files: files)
    }

    func delete(_ id: String) {
        guard Self.isValid(id: id) else { return }
        try? FileManager.default.removeItem(at: directory(for: id))
    }

    /// Ids of the payloads that are waiting, oldest first. Folders that are stale or unreadable are removed.
    func pendingIDs(now: Date = Date()) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var found: [(id: String, at: Date)] = []
        for name in names where Self.isValid(id: name) {
            if let loaded = load(name, now: now) { found.append((name, loaded.payload.createdAt)) } else { delete(name) }
        }
        return found.sorted { $0.at < $1.at }.map(\.id)
    }

    // MARK: Names

    static func safeName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" && $0 != "\\" })
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 120 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(100))
            name = ext.isEmpty ? stem : stem + "." + String(ext.prefix(12))
        }
        return name.isEmpty ? "attachment" : name
    }

    static func uniqueName(_ name: String, among taken: [String]) -> String {
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(name.lowercased()) else { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            if !used.contains(candidate.lowercased()) { return candidate }
            n += 1
        }
    }
}

/// Something one app shared. The extension reads these from the item providers; the draft is built from them.
enum SharedPiece: Equatable, Sendable {
    case text(String)
    case link(URL)
    case file(URL, name: String?)
}

enum ShareDraft {
    /// The subject and body of a draft made from what was shared. `title` is the title the host app gave the item.
    static func subjectAndBody(pieces: [SharedPiece], title: String?) -> (subject: String?, body: String?) {
        var texts: [String] = []
        var links: [URL] = []
        var fileNames: [String] = []
        for piece in pieces {
            switch piece {
            case .text(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { texts.append(trimmed) }
            case .link(let url):
                if !links.contains(url) { links.append(url) }
            case .file(let url, let name):
                fileNames.append(name ?? url.lastPathComponent)
            }
        }
        // A text that only repeats a shared link adds nothing
        let linkText = Set(links.map(\.absoluteString))
        texts.removeAll { linkText.contains($0) }
        var parts = texts
        if !links.isEmpty { parts.append(links.map(\.absoluteString).joined(separator: "\n")) }
        var body: String? = parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        if let current = body, current.utf8.count > SharePayloadStore.maxBodyBytes {
            body = String(decoding: current.utf8.prefix(SharePayloadStore.maxBodyBytes), as: UTF8.self)
        }
        return (subject(title: title, texts: texts, links: links, fileNames: fileNames), body)
    }

    static func subject(title: String?, texts: [String], links: [URL], fileNames: [String]) -> String? {
        func line(_ text: String) -> String? {
            let first = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
            guard let first, !first.isEmpty else { return nil }
            return first.count > 80 ? String(first.prefix(80)) + "…" : first
        }
        if let title, let value = line(title) { return value }
        if let text = texts.first, let value = line(text) { return value }
        if let host = links.first?.host { return host }
        if fileNames.count == 1 { return fileNames[0] }
        if fileNames.count > 1 { return "\(fileNames.count) files" }
        return nil
    }

    /// Addresses typed into the To field: separated by commas, semicolons or spaces; anything without an `@` is left out.
    static func recipients(from text: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)
        var seen = Set<String>()
        return text.components(separatedBy: separators).filter { token in
            guard token.contains("@"), !token.hasPrefix("@"), !token.hasSuffix("@") else { return false }
            return seen.insert(token.lowercased()).inserted
        }
    }
}

extension ShareLink {
    /// True for `openhuman://compose?share=...`, whether or not the id is usable. The app takes such a link itself
    /// and never hands it to the general link router.
    static func carriesShare(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "openhuman", url.host?.lowercased() == "compose" else { return false }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "share" } == true
    }
}
