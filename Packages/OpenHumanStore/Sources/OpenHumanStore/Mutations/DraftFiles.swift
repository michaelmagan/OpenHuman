import Foundation
import GRDB
import OpenHumanCore

// Why: a draft's files are removed with its folder when it is sent or discarded, but files staged under a composer's
// own id (a new message's first attachment, copies kept while it holds typing) and folders whose removal failed are
// never reached that way. The sweep removes what nothing can still need.
enum DraftFiles {
    // A folder changed more recently than this may belong to a save or a staging still under way
    static let orphanGrace: TimeInterval = 3600
    // A composer's recovery record; a folder holding one is never swept
    static let recoveryRecordName = "draft.json"
    static let localPathPrefix = "Drafts/"

    // The folder a stored attachment's local path points into
    static func folder(ofLocalPath path: String?) -> String? {
        guard let path, path.hasPrefix(localPathPrefix) else { return nil }
        let name = path.dropFirst(localPathPrefix.count).split(separator: "/", omittingEmptySubsequences: false).first
        guard let name, isFolderName(name) else { return nil }
        return String(name)
    }

    static func isFolderName(_ name: Substring) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.hasPrefix(".") && !name.contains("/")
    }

    // Folders in text that may hold a draft's content as JSON (an agent's snapshot, a conflict copy), with or without
    // escaped slashes
    static func folders(mentionedIn json: String) -> Set<String> {
        var names = Set<String>()
        for marker in ["Drafts/", "Drafts\\/"] {
            var rest = json[...]
            while let range = rest.range(of: marker) {
                let tail = rest[range.upperBound...]
                let name = tail.prefix { $0 != "/" && $0 != "\\" && $0 != "\"" }
                if isFolderName(name) { names.insert(String(name)) }
                rest = tail
            }
        }
        return names
    }

    /// The folders a draft can still need: each draft that can still be edited or sent, each draft an unfinished
    /// operation names, and every folder their files sit in.
    static func referencedFolders(in db: Database) throws -> Set<String> {
        let rows = try Row.fetchAll(db, sql: """
            SELECT draft_uuid, attachments_json, agent_snapshot_json, remote_conflict_json FROM drafts
            WHERE state IN ('editing', 'scheduled', 'sending', 'failed')
               OR draft_uuid IN (SELECT json_extract(payload_json, '$.draftID') FROM pending_operations
                                 WHERE status IN ('pending', 'in_flight')
                                   AND json_extract(payload_json, '$.draftID') IS NOT NULL)
            """)
        var names = Set<String>()
        for row in rows {
            names.insert(row["draft_uuid"])
            let attachments: String = row["attachments_json"]
            for attachment in DraftRowCodec.decodeAttachments(attachments) {
                if let folder = folder(ofLocalPath: attachment.localPath) { names.insert(folder) }
            }
            // Read as text as well, so a path the decoder can't read is still kept
            names.formUnion(folders(mentionedIn: attachments))
            for column in ["agent_snapshot_json", "remote_conflict_json"] {
                let json: String? = row[column]
                if let json { names.formUnion(folders(mentionedIn: json)) }
            }
        }
        // An operation whose draft row is gone still keeps a folder of its draft's name
        let named = try String.fetchAll(db, sql: """
            SELECT json_extract(payload_json, '$.draftID') FROM pending_operations
            WHERE status IN ('pending', 'in_flight') AND json_extract(payload_json, '$.draftID') IS NOT NULL
            """)
        names.formUnion(named)
        return names
    }

    /// The folders holding a record of text kept as a new draft in `account` and not stored yet. Such a record sits
    /// under its composer's id, which no draft row of the account names.
    static func keptRecordFolders(of account: AccountID, in root: URL, fileManager fm: FileManager) -> [String] {
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().filter { name in
            guard isFolderName(name[...]) else { return false }
            let url = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(recoveryRecordName)
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kept = record["kept"] as? [String: Any],
                  let owner = kept["account"] as? NSNumber else { return false }
            return owner.int64Value == account.rawValue
        }
    }

    // The newest change in the folder or anything inside it
    static func lastChange(of folder: URL, fileManager fm: FileManager) -> Date? {
        let attributes = try? fm.attributesOfItem(atPath: folder.path)
        var newest = attributes?[.modificationDate] as? Date
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: [], errorHandler: { _, _ in true }) else { return newest }
        for case let url as URL in walker {
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else {
                // Unreadable: treated as new, so it is kept
                return .distantFuture
            }
            if newest.map({ date > $0 }) ?? true { newest = date }
        }
        return newest
    }
}

extension MailStore {
    /// Removes the folders under `Drafts/` that nothing can still need: no draft that can still be edited or sent and
    /// no unfinished operation points into them, they hold no recovery record, no composer has claimed them in
    /// `claims`, and nothing in them changed for `DraftFiles.orphanGrace`. Returns the names of the folders removed.
    @discardableResult
    public func sweepDraftFiles(claims: DraftFolderClaims, now: Date = Date()) -> [String] {
        guard bumpsChangeFeed, !readOnly else { return [] }
        let fm = FileManager.default
        let root = location.draftsDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: root.path), !names.isEmpty else { return [] }
        // Unreadable references: nothing is removed
        guard let referenced = try? read({ try DraftFiles.referencedFolders(in: $0) }) else { return [] }
        var removed: [String] = []
        for name in names.sorted() where DraftFiles.isFolderName(name[...]) && !referenced.contains(name) {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            // Why this order: a record is removed only after its folder is claimed (kept text stored at launch), so
            // a folder whose record is gone by now is seen as claimed below
            guard !fm.fileExists(atPath: folder.appendingPathComponent(DraftFiles.recoveryRecordName).path) else { continue }
            guard !claims.claimed.contains(name) else { continue }
            guard let changed = DraftFiles.lastChange(of: folder, fileManager: fm),
                  now.timeIntervalSince(changed) >= DraftFiles.orphanGrace else { continue }
            do {
                try fm.removeItem(at: folder)
                removed.append(name)
            } catch {
                Log(.store).error("draft folder could not be removed (\(storeLogCode(error)))")
            }
        }
        return removed
    }
}
