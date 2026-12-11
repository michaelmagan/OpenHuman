import Foundation
import GRDB
import OpenHumanCore

// The one-time pass over messages decoded before UTF-8 under a Western single-byte label was read as UTF-8. It walks
// each account's messages newest first, up to the newest one stored when the pass began, and names those whose subject,
// sender name or body holds a character pair a wrong Western decode leaves behind. Nothing here rewrites text: the
// sync downloads the named messages again and stores what the server's bytes decode to.
extension MailStore {
    static let charsetRecheckVersion = 1

    static func charsetRecheckTask(_ account: AccountID) -> String {
        "repair.charset.v\(charsetRecheckVersion).account.\(account.rawValue)"
    }

    // A UTF-8 lead byte read as Latin-1 (Â to ô) followed by a continuation byte read as Latin-1 (U+0080 to U+00BF)
    // or as cp1252 punctuation, as in "â€™" for "’" or "Ã©" for "é"
    static let charsetMojibakeGlob = "*[\u{C2}-\u{F4}][\u{80}-\u{BF}€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ]*"

    struct CharsetRecheckCursor: Equatable {
        var ceiling: Int64
        var date: Int64
        var mid: Int64

        init(ceiling: Int64, date: Int64 = .max, mid: Int64 = .max) {
            self.ceiling = ceiling
            self.date = date
            self.mid = mid
        }

        init?(_ text: String) {
            let parts = text.split(separator: " ").compactMap { Int64($0) }
            guard parts.count == 3 else { return nil }
            self.init(ceiling: parts[0], date: parts[1], mid: parts[2])
        }

        var encoded: String { "\(ceiling) \(date) \(mid)" }
    }

    public func charsetRecheckBatch(account: AccountID, scanLimit: Int, candidateLimit: Int) throws -> CharsetRecheckBatch? {
        let scan = max(scanLimit, 1), cap = max(candidateLimit, 1)
        return try read { db in
            var resumed: CharsetRecheckCursor?
            if let saved = try Row.fetchOne(db, sql: "SELECT state, cursor FROM maintenance_tasks WHERE task = ?",
                                            arguments: [Self.charsetRecheckTask(account)]) {
                let state: String = saved["state"]
                if state == "done" { return nil }
                let cursor: String? = saved["cursor"]
                resumed = cursor.flatMap { CharsetRecheckCursor($0) }
            }
            var position: CharsetRecheckCursor
            if let resumed {
                position = resumed
            } else {
                let newest = try Int64.fetchOne(db, sql: "SELECT MAX(mid) FROM messages WHERE account_id = ?",
                                                arguments: [account.rawValue])
                position = CharsetRecheckCursor(ceiling: newest ?? 0)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT mid, internal_date, gmail_message_id, body_state FROM messages
                WHERE account_id = ? AND mid <= ? AND is_draft = 0 AND (internal_date, mid) < (?, ?)
                ORDER BY internal_date DESC, mid DESC
                LIMIT ?
                """, arguments: [account.rawValue, position.ceiling, position.date, position.mid, scan])
            // Why: a separate query, so the pattern only reads the bodies of this window, never a whole account's
            let glob = Self.charsetMojibakeGlob
            let window = "[" + rows.map { String($0["mid"] as Int64) }.joined(separator: ",") + "]"
            let suspects = Set(try Int64.fetchAll(db, sql: """
                SELECT m.mid FROM messages m LEFT JOIN message_bodies b ON b.mid = m.mid
                WHERE m.mid IN (SELECT value FROM json_each(?))
                  AND (m.subject GLOB ? OR COALESCE(m.from_name, '') GLOB ?
                       OR COALESCE(b.text, '') GLOB ? OR COALESCE(b.html, '') GLOB ?)
                """, arguments: [window, glob, glob, glob, glob]))
            var batch = CharsetRecheckBatch(cursor: position.encoded, reachedEnd: rows.count < scan)
            for (index, row) in rows.enumerated() {
                position.date = row["internal_date"]
                position.mid = row["mid"]
                guard suspects.contains(position.mid) else { continue }
                let id = GmailMessageID(row["gmail_message_id"] as String)
                batch.candidates.append(id)
                if (row["body_state"] as Int) == BodyState.stored.rawValue { batch.withStoredBody.insert(id) }
                if batch.candidates.count >= cap {
                    if index < rows.count - 1 { batch.reachedEnd = false }
                    break
                }
            }
            batch.cursor = position.encoded
            return batch
        }
    }

    public func completeCharsetRecheckBatch(_ batch: CharsetRecheckBatch, account: AccountID) throws {
        try write(countsAsActivity: false) { db in
            try db.execute(sql: """
                INSERT INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(task) DO UPDATE SET state = excluded.state, cursor = excluded.cursor, updated_at = excluded.updated_at
                """, arguments: [Self.charsetRecheckTask(account), batch.reachedEnd ? "done" : "running", batch.cursor,
                                 nowMillis()])
        }
    }
}
