import Foundation
import GRDB
import OpenHumanCore

// The one-time pass over stored mail an earlier parser read wrong. The store keeps no raw source, so nothing here
// rewrites text from what is stored: it walks each account's messages newest first, up to the newest one stored when
// the pass began, and names those that show a known fault. The sync downloads the named messages again, and
// `applyBodyRepair` writes only what differs. Version 2 covers text read in the wrong charset (including the invisible
// C1 controls an iso-8859-1 read of cp1252 punctuation left) and bodies built from the wrong MIME parts. A higher
// version starts a new pass for every account.
extension MailStore {
    static let bodyRepairVersion = 2

    static func bodyRepairTask(_ account: AccountID) -> String {
        "repair.body.v\(bodyRepairVersion).account.\(account.rawValue)"
    }

    // cp1252's characters for the bytes 0x80 to 0x9F
    static let cp1252Punctuation = "€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ"

    // Every pattern below holds one of these, so text without any is read once and skipped
    static let mojibakeLeadGlob = "*[\u{80}-\u{9F}ÂÃÄÅâ]*"

    // What a wrong Western read of UTF-8 or cp1252 leaves behind. A lone accented letter followed by punctuation or a
    // no-break space, as in correct French "été\u{A0}:" or "café’s", matches none of them.
    static let mojibakeGlobs = [
        // A C1 control, as in "don\u{92}t" for "don’t" read as iso-8859-1
        "*[\u{80}-\u{9F}]*",
        // A two-byte UTF-8 letter read as cp1252, as in "Ã©" for "é" or "Å’" for "Œ"
        "*[ÃÄÅ][\u{80}-\u{BF}" + cp1252Punctuation + "]*",
        // A no-break space or Latin-1 sign read as cp1252, as in "Â£" for "£"
        "*Â[\u{A0}-\u{BF}]*",
        // Three-byte UTF-8 punctuation read as cp1252, as in "â€™" for "’"
        "*â[" + cp1252Punctuation + "][\u{80}-\u{BF}" + cp1252Punctuation + "]*",
    ]

    // Alternatives for other readers that an earlier parser listed as attachments
    static let unshownAlternativeTypes = ["text/x-amp-html", "text/watch-html", "text/enriched", "text/richtext"]

    // Stored HTML at most this long is checked for having nothing to show
    static let blankHTMLCheckBytes = 4096

    struct BodyRepairCursor: Equatable {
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

    static func mojibakeSQL(_ column: String) -> String {
        let any = mojibakeGlobs.indices.map { "\(column) GLOB :g\($0)" }.joined(separator: " OR ")
        return "(\(column) GLOB :lead AND (\(any)))"
    }

    // Bodies an earlier parser assembled from the wrong parts: nothing kept, a text part and an HTML part of
    // multipart/mixed joined with a rule, HTML fragments split around attachments joined with a rule, a charset
    // fallback, or an alternative for other readers listed as a file. A charset warning counts unless it only says
    // UTF-8 bytes were read as UTF-8, so the count of "charset:" must exceed the count of "; used utf-8".
    static let bodyChoiceSQL = """
        (m.body_state = 2 AND b.mid IS NOT NULL AND (
            (trim(COALESCE(b.text, ''), ' \t\r\n') = '' AND trim(COALESCE(b.html, ''), ' \t\r\n') = '')
            OR (instr(b.html, '<hr>') > 0
                AND (instr(b.html, '<div style="white-space:pre-wrap">') > 0 OR b.html LIKE '%</html>%<hr>%'))
            OR (b.decode_warnings IS NOT NULL
                AND (length(b.decode_warnings) - length(replace(b.decode_warnings, 'charset:', ''))) / 8
                    > (length(b.decode_warnings) - length(replace(b.decode_warnings, '; used utf-8', ''))) / 12)
            OR instr(COALESCE(b.decode_warnings, ''), 'body part stored as an attachment') > 0
            OR EXISTS (SELECT 1 FROM attachments a WHERE a.mid = m.mid
                       AND lower(a.mime_type) IN (SELECT value FROM json_each(:alternatives)))))
        """

    public func bodyRepairBatch(account: AccountID, scanLimit: Int, candidateLimit: Int) throws -> BodyRepairBatch? {
        let scan = max(scanLimit, 1), cap = max(candidateLimit, 1)
        return try read { db in
            var resumed: BodyRepairCursor?
            if let saved = try Row.fetchOne(db, sql: "SELECT state, cursor FROM maintenance_tasks WHERE task = ?",
                                            arguments: [Self.bodyRepairTask(account)]) {
                let state: String = saved["state"]
                if state == "done" { return nil }
                let cursor: String? = saved["cursor"]
                resumed = cursor.flatMap { BodyRepairCursor($0) }
            }
            var position: BodyRepairCursor
            if let resumed {
                position = resumed
            } else {
                let newest = try Int64.fetchOne(db, sql: "SELECT MAX(mid) FROM messages WHERE account_id = ?",
                                                arguments: [account.rawValue])
                position = BodyRepairCursor(ceiling: newest ?? 0)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT mid, internal_date, gmail_message_id, body_state FROM messages
                WHERE account_id = ? AND mid <= ? AND is_draft = 0 AND (internal_date, mid) < (?, ?)
                ORDER BY internal_date DESC, mid DESC
                LIMIT ?
                """, arguments: [account.rawValue, position.ceiling, position.date, position.mid, scan])
            // Why: separate queries, so the patterns only read the bodies of this window, never a whole account's
            let window = "[" + rows.map { String($0["mid"] as Int64) }.joined(separator: ",") + "]"
            var arguments: [String: (any DatabaseValueConvertible)?] = [
                "window": window, "lead": Self.mojibakeLeadGlob,
                "alternatives": "[" + Self.unshownAlternativeTypes.map { "\"\($0)\"" }.joined(separator: ",") + "]",
            ]
            for (index, glob) in Self.mojibakeGlobs.enumerated() { arguments["g\(index)"] = glob }
            let textColumns = ["m.subject", "COALESCE(m.from_name, '')", "COALESCE(b.text, '')", "COALESCE(b.html, '')"]
            var suspects = Set(try Int64.fetchAll(db, sql: """
                SELECT m.mid FROM messages m LEFT JOIN message_bodies b ON b.mid = m.mid
                WHERE m.mid IN (SELECT value FROM json_each(:window))
                  AND (\(textColumns.map(Self.mojibakeSQL).joined(separator: " OR ")) OR \(Self.bodyChoiceSQL))
                """, arguments: StatementArguments(arguments)))
            // An HTML alternative with nothing to show used to hide a plain-text one; only short HTML is read here
            for row in try Row.fetchAll(db, sql: """
                SELECT b.mid, b.html FROM message_bodies b JOIN messages m ON m.mid = b.mid
                WHERE b.mid IN (SELECT value FROM json_each(?)) AND m.body_state = 2 AND b.html IS NOT NULL
                  AND b.html_byte_count <= ? AND trim(COALESCE(b.text, ''), ' \t\r\n') <> ''
                """, arguments: [window, Self.blankHTMLCheckBytes]) {
                let mid: Int64 = row["mid"]
                if !suspects.contains(mid), Self.htmlShowsNothing(row["html"]) { suspects.insert(mid) }
            }
            var batch = BodyRepairBatch(cursor: position.encoded, reachedEnd: rows.count < scan)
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

    public func completeBodyRepairBatch(_ batch: BodyRepairBatch, account: AccountID) throws {
        try write(countsAsActivity: false) { db in
            try db.execute(sql: """
                INSERT INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(task) DO UPDATE SET state = excluded.state, cursor = excluded.cursor, updated_at = excluded.updated_at
                """, arguments: [Self.bodyRepairTask(account), batch.reachedEnd ? "done" : "running", batch.cursor,
                                 nowMillis()])
        }
    }

    // Stores what a fresh download of each message gives, through the ordinary upsert so the search index, snippet
    // and thread summary follow. A message no longer stored is not added back, a body is never replaced by one with
    // nothing in it, and a body that reads the same is not written. Returns how many messages read differently.
    @discardableResult
    public func applyBodyRepair(_ messages: [MessageUpsert], account: AccountID) throws -> Int {
        var repaired = 0
        _ = try upsert(messages, account: account, generation: nil) { db, incoming in
            let result = try Self.bodyRepairChanges(incoming, account: account.rawValue, in: db)
            repaired = result.repaired
            return result.messages
        }
        return repaired
    }

    static func bodyRepairChanges(_ messages: [MessageUpsert], account: Int64,
                                  in db: Database) throws -> (messages: [MessageUpsert], repaired: Int) {
        var kept: [MessageUpsert] = []
        var repaired = 0
        for var message in messages {
            guard let row = try Row.fetchOne(db.cached("""
                SELECT m.subject, m.from_name, b.mid AS body_mid, b.html, b.text, b.text_format
                FROM messages m LEFT JOIN message_bodies b ON b.mid = m.mid
                WHERE m.account_id = ? AND m.gmail_message_id = ?
                """), arguments: [account, message.gmailMessageID.rawValue]) else { continue }
            var changed = false
            if let headers = message.headers,
               headers.subject != (row["subject"] as String? ?? "") || headers.from?.name != (row["from_name"] as String?) {
                changed = true
            }
            if let body = message.body {
                let storedHTML: String? = row["html"]
                let storedText: String? = row["text"]
                let storedFormat = (row["text_format"] as String?) ?? BodyTextFormat.fixed.rawValue
                if !hasContent(html: body.html, text: body.text), hasContent(html: storedHTML, text: storedText) {
                    message.body = nil
                    message.attachments = nil
                } else if (row["body_mid"] as Int64?) != nil, body.html == storedHTML, body.text == storedText,
                          body.textFormat.rawValue == storedFormat {
                    message.body = nil
                } else {
                    changed = true
                }
            }
            if changed { repaired += 1 }
            kept.append(message)
        }
        return (kept, repaired)
    }

    static func hasContent(html: String?, text: String?) -> Bool {
        func filled(_ s: String?) -> Bool { s?.unicodeScalars.contains { !$0.properties.isWhitespace } ?? false }
        return filled(html) || filled(text)
    }

    // A rough test for HTML that shows no text and no picture. A false match only costs one more download: the
    // parser decides what the body is.
    static func htmlShowsNothing(_ html: String) -> Bool {
        var visible = html.lowercased()
        for tag in ["<img", "<svg", "<video", "<picture", "<object", "<embed", "<iframe", "<canvas", "<input", "<hr"]
        where visible.contains(tag) {
            return false
        }
        for (open, close) in [("<!--", "-->"), ("<head>", "</head>"), ("<head ", "</head>"), ("<style", "</style>"),
                              ("<script", "</script>"), ("<title", "</title>"), ("<", ">")] {
            visible = removing(visible, from: open, to: close)
        }
        for entity in ["&nbsp;", "&#160;", "&#xa0;", "&zwnj;", "&zwj;", "&#8203;", "&#x200b;"] {
            visible = visible.replacingOccurrences(of: entity, with: " ")
        }
        return visible.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.properties.generalCategory == .format }
    }

    private static func removing(_ text: String, from open: String, to close: String) -> String {
        var out = ""
        var rest = text[...]
        while let start = rest.range(of: open) {
            out += rest[..<start.lowerBound]
            guard let end = rest[start.upperBound...].range(of: close) else { return out }
            rest = rest[end.upperBound...]
        }
        return out + rest
    }
}
