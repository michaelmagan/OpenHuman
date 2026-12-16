import Foundation
import GRDB

enum AttachmentRows {
    struct StoredRow: Equatable {
        var partID: String
        var gmailAttachmentID: String?
        var filename: String
        var mimeType: String
        var size: Int
        var contentID: String?
        var isInline: Bool
    }

    static func fetchExisting(mids: [Int64], in db: Database) throws -> [Int64: [String: StoredRow]] {
        guard !mids.isEmpty else { return [:] }
        var byMid: [Int64: [String: StoredRow]] = [:]
        for start in stride(from: 0, to: mids.count, by: 500) {
            let chunk = mids[start..<min(start + 500, mids.count)]
            for r in try Row.fetchAll(db.cached("""
                SELECT mid, part_id, gmail_attachment_id, filename, mime_type, size, content_id, is_inline
                FROM attachments WHERE mid IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk)]) {
                let mid: Int64 = r["mid"]
                let row = StoredRow(partID: r["part_id"], gmailAttachmentID: r["gmail_attachment_id"],
                                    filename: r["filename"], mimeType: r["mime_type"], size: r["size"],
                                    contentID: r["content_id"], isInline: r["is_inline"])
                byMid[mid, default: [:]][row.partID] = row
            }
        }
        return byMid
    }

    @discardableResult
    static func replace(mid: Int64, account: Int64, _ attachments: [AttachmentUpsert],
                        existing prefetched: [String: StoredRow]? = nil, isNew: Bool = false,
                        in db: Database) throws -> (changed: Bool, filenamesChanged: Bool) {
        let existingMap: [String: StoredRow]
        if isNew {
            existingMap = [:]
        } else if let prefetched {
            existingMap = prefetched
        } else {
            var loaded: [String: StoredRow] = [:]
            for r in try Row.fetchAll(db.cached("""
                SELECT part_id, gmail_attachment_id, filename, mime_type, size, content_id, is_inline
                FROM attachments WHERE mid = ?
                """), arguments: [mid]) {
                let row = StoredRow(partID: r["part_id"], gmailAttachmentID: r["gmail_attachment_id"],
                                    filename: r["filename"], mimeType: r["mime_type"], size: r["size"],
                                    contentID: r["content_id"], isInline: r["is_inline"])
                loaded[row.partID] = row
            }
            existingMap = loaded
        }
        var keep = Set<String>()
        var changed = false
        var filenamesChanged = false
        for a in attachments where keep.insert(a.partID).inserted {
            let mimeType = a.mimeType.isEmpty ? "application/octet-stream" : a.mimeType
            let size = max(a.size, 0)
            let contentID = a.contentID.map(stripBrackets)
            let desired = StoredRow(partID: a.partID, gmailAttachmentID: a.gmailAttachmentID, filename: a.filename,
                                    mimeType: mimeType, size: size, contentID: contentID, isInline: a.isInline)
            if let old = existingMap[a.partID] {
                if old == desired { continue }
                if old.filename != desired.filename { filenamesChanged = true }
            } else {
                filenamesChanged = true
            }
            changed = true
            try db.cached("""
                INSERT INTO attachments (mid, account_id, part_id, gmail_attachment_id, filename, mime_type, size,
                                         content_id, is_inline)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (mid, part_id) DO UPDATE SET gmail_attachment_id = excluded.gmail_attachment_id,
                    filename = excluded.filename, mime_type = excluded.mime_type, size = excluded.size,
                    content_id = excluded.content_id, is_inline = excluded.is_inline
                """).execute(arguments: [mid, account, a.partID, a.gmailAttachmentID, a.filename,
                                 mimeType, size, contentID, a.isInline])
        }
        for part in existingMap.keys where !keep.contains(part) {
            changed = true
            filenamesChanged = true
            try db.cached("DELETE FROM attachments WHERE mid = ? AND part_id = ?").execute(arguments: [mid, part])
        }
        return (changed, filenamesChanged)
    }

    static func hasAttachments(_ attachments: [AttachmentUpsert]) -> Bool {
        attachments.contains { !$0.isInline }
    }

    static func stripBrackets(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
    }
}
