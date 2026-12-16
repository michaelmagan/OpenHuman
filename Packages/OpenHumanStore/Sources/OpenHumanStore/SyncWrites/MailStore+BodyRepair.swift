import Foundation
import GRDB
import OpenHumanCore

// The one-time pass over stored mail an earlier parser read wrong. The store keeps no raw source, so nothing here
// rewrites text from what is stored: it walks each account's messages newest first, up to the newest one stored when
// the pass began, and names those that show a known fault. The sync downloads the named messages again, and
// `applyBodyRepair` writes only what differs. Version 2 covers text read in the wrong charset (including the invisible
// C1 controls an iso-8859-1 read of cp1252 punctuation left) and bodies built from the wrong MIME parts. Version 3
// adds bodies that left out a part Gmail sent by attachment ID alone. A higher version starts a new pass for every
// account; an account that finished version 2 looks only for what version 3 added.
extension MailStore {
    static let bodyRepairVersion = 3

    static func bodyRepairTask(_ account: AccountID, version: Int = bodyRepairVersion) -> String {
        "repair.body.v\(version).account.\(account.rawValue)"
    }

    // cp1252's characters for the bytes 0x80 to 0x9F
    static let cp1252Punctuation = "€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ"

    // A UTF-8 continuation byte read as cp1252: a Latin-1 sign or cp1252 punctuation
    static let continuation = "\u{80}-\u{BF}" + cp1252Punctuation
    // UTF-8 lead bytes 0xE0 to 0xEE read as cp1252; 0xE2 (punctuation) has a pattern of its own
    static let threeByteLeads = "àãäåæçèéêëìíîï"

    // Every pattern below holds one of these, so text without any is read once and skipped
    static let mojibakeLeadGlob = "*[\u{80}-\u{9F}ÂÃÄÅâÆÈÎÏÐÑ×ØÙ" + threeByteLeads + "áð]*"

    // What a wrong Western read of UTF-8 or cp1252 leaves behind. Each pattern is narrow enough that correct French,
    // Spanish, Italian, German, Portuguese, Nordic, Polish, Czech, Romanian, Turkish and Vietnamese text matches none:
    // a lone accented letter followed by punctuation or a no-break space, as in "été\u{A0}:", "CAFÉ…”" or "ÞAÐ…",
    // is not a signature.
    static let mojibakeGlobs = [
        // A C1 control, as in "don\u{92}t" for "don’t" read as iso-8859-1
        "*[\u{80}-\u{9F}]*",
        // A two-byte UTF-8 letter read as cp1252, as in "Ã©" for "é" or "Å’" for "Œ"
        "*[ÃÄÅ][" + continuation + "]*",
        // A no-break space or Latin-1 sign read as cp1252, as in "Â£" for "£"
        "*Â[\u{A0}-\u{BF}]*",
        // Three-byte UTF-8 punctuation read as cp1252, as in "â€™" for "’"
        "*â[" + cp1252Punctuation + "][" + continuation + "]*",
        // Greek or Hebrew, as in "Î©" for "Ω" or "×©" for "ש"
        "*[ÎÏ×][" + continuation + "]*",
        // Two Cyrillic letters, as in "Ð¿Ñ€" for "пр"; Icelandic "Ð" ends words, so one is not enough
        "*[ÐÑ][" + continuation + "][ÐÑ][" + continuation + "]*",
        // Two Arabic letters, as in "Ù…Ø±" for "مر"; Danish "Ø" and Italian "Ù" end words
        "*[ØÙ][" + continuation + "][ØÙ][" + continuation + "]*",
        // Vietnamese "ơ" or "ư", as in "Æ¡"
        "*Æ[\u{A1}-\u{BF}]*",
        // Romanian "ș" or "ț", as in "È™"
        "*È[˜™š›]*",
        // Two three-byte characters in a row (CJK, kana, Hangul, Thai, Indic), as in "ä¸\u{AD}æ–‡" for "中文"
        "*[" + threeByteLeads + "][" + continuation + "][" + continuation + "][" + threeByteLeads + "]["
            + continuation + "][" + continuation + "]*",
        // A Vietnamese letter with two marks, as in "áº¡" for "ạ"
        "*á[¸¹º»][" + continuation + "]*",
        // A byte order mark, as in "ï»¿"
        "*ï»¿*",
        // An emoji, as in "ðŸ˜€" for "😀"
        "*ðŸ*",
    ]

    // Alternatives for other readers that an earlier parser listed as attachments
    static let unshownAlternativeTypes = ["text/x-amp-html", "text/watch-html", "text/enriched", "text/richtext"]

    // Stored HTML at most this long is checked for having nothing to show
    static let blankHTMLCheckBytes = 4096

    // "ceiling date mid", then "attempts id,id" while failed downloads wait for a retry
    struct BodyRepairCursor: Equatable {
        var ceiling: Int64
        var date: Int64
        var mid: Int64
        var attempts = 0
        var retry: [String] = []

        init(ceiling: Int64, date: Int64 = .max, mid: Int64 = .max) {
            self.ceiling = ceiling
            self.date = date
            self.mid = mid
        }

        init?(_ text: String) {
            let fields = text.split(separator: " ")
            guard fields.count == 3 || fields.count == 5 else { return nil }
            let numbers = fields.prefix(4).compactMap { Int64($0) }
            guard numbers.count == min(fields.count, 4) else { return nil }
            self.init(ceiling: numbers[0], date: numbers[1], mid: numbers[2])
            if fields.count == 5 {
                attempts = Int(numbers[3])
                retry = fields[4].split(separator: ",").map(String.init)
            }
        }

        var position: BodyRepairCursor { BodyRepairCursor(ceiling: ceiling, date: date, mid: mid) }

        var encoded: String {
            let base = "\(ceiling) \(date) \(mid)"
            return retry.isEmpty ? base : base + " \(attempts) " + retry.joined(separator: ",")
        }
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
            \(attachmentBackedSQL)
            OR (trim(COALESCE(b.text, ''), ' \t\r\n') = '' AND trim(COALESCE(b.html, ''), ' \t\r\n') = '')
            OR (instr(b.html, '<hr>') > 0
                AND (instr(b.html, '<div style="white-space:pre-wrap">') > 0 OR b.html LIKE '%</html>%<hr>%'))
            OR (b.decode_warnings IS NOT NULL
                AND (length(b.decode_warnings) - length(replace(b.decode_warnings, 'charset:', ''))) / 8
                    > (length(b.decode_warnings) - length(replace(b.decode_warnings, '; used utf-8', ''))) / 12)
            OR EXISTS (SELECT 1 FROM attachments a WHERE a.mid = m.mid
                       AND lower(a.mime_type) IN (SELECT value FROM json_each(:alternatives)))))
        """

    // Bodies an earlier parser left a part out of, because Gmail sent the part by attachment ID alone
    static let attachmentBackedSQL = "instr(COALESCE(b.decode_warnings, ''), '\(attachmentBackedWarning)') > 0"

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
            if let resumed, !resumed.retry.isEmpty {
                return try Self.bodyRepairRetry(resumed, account: account, in: db)
            }
            // Why: what version 2 named is repaired already, and naming it again would download it again
            let previous = try String.fetchOne(db, sql: "SELECT state FROM maintenance_tasks WHERE task = ?",
                                               arguments: [Self.bodyRepairTask(account, version: Self.bodyRepairVersion - 1)])
            let onlyNewShapes = previous == "done"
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
            var suspects: Set<Int64>
            if onlyNewShapes {
                suspects = Set(try Int64.fetchAll(db, sql: """
                    SELECT m.mid FROM messages m JOIN message_bodies b ON b.mid = m.mid
                    WHERE m.mid IN (SELECT value FROM json_each(?)) AND m.body_state = 2 AND \(Self.attachmentBackedSQL)
                    """, arguments: [window]))
            } else {
                var arguments: [String: (any DatabaseValueConvertible)?] = [
                    "window": window, "lead": Self.mojibakeLeadGlob,
                    "alternatives": "[" + Self.unshownAlternativeTypes.map { "\"\($0)\"" }.joined(separator: ",") + "]",
                ]
                for (index, glob) in Self.mojibakeGlobs.enumerated() { arguments["g\(index)"] = glob }
                let textColumns = ["m.subject", "COALESCE(m.from_name, '')", "COALESCE(b.text, '')", "COALESCE(b.html, '')"]
                suspects = Set(try Int64.fetchAll(db, sql: """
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

    // Why: only the messages that failed are downloaded again, so a message Gmail keeps failing on cannot make the
    // rest of its window download on every run
    static func bodyRepairRetry(_ cursor: BodyRepairCursor, account: AccountID, in db: Database) throws -> BodyRepairBatch {
        var stored: [String: Int] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT gmail_message_id, body_state FROM messages
            WHERE account_id = ? AND is_draft = 0 AND gmail_message_id IN (SELECT value FROM json_each(?))
            """, arguments: [account.rawValue, SQLJSON.stringArray(cursor.retry)]) {
            let id: String = row["gmail_message_id"]
            let state: Int = row["body_state"]
            stored[id] = state
        }
        var batch = BodyRepairBatch(cursor: cursor.position.encoded, reachedEnd: false, attempts: cursor.attempts)
        for raw in cursor.retry {
            guard let state = stored[raw] else { continue }
            let id = GmailMessageID(raw)
            batch.candidates.append(id)
            if state == BodyState.stored.rawValue { batch.withStoredBody.insert(id) }
        }
        return batch
    }

    public func completeBodyRepairBatch(_ batch: BodyRepairBatch, account: AccountID) throws {
        try saveBodyRepair(state: batch.reachedEnd ? "done" : "running", cursor: batch.cursor, account: account)
    }

    public func retryBodyRepairBatch(_ batch: BodyRepairBatch, failed: [GmailMessageID], account: AccountID) throws {
        guard !failed.isEmpty, var cursor = BodyRepairCursor(batch.cursor) else {
            return try completeBodyRepairBatch(batch, account: account)
        }
        cursor.attempts = batch.attempts + 1
        cursor.retry = failed.map(\.rawValue)
        try saveBodyRepair(state: "running", cursor: cursor.encoded, account: account)
    }

    private func saveBodyRepair(state: String, cursor: String, account: AccountID) throws {
        try write(countsAsActivity: false) { db in
            try db.execute(sql: """
                INSERT INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(task) DO UPDATE SET state = excluded.state, cursor = excluded.cursor, updated_at = excluded.updated_at
                """, arguments: [Self.bodyRepairTask(account), state, cursor, nowMillis()])
        }
    }

    // Stores what a fresh download of each message gives, through the ordinary upsert so the search index, snippet
    // and thread summary follow. A message no longer stored is not added back, a body that shows something is never
    // replaced by one that shows nothing or by one missing a part the stored body had, and a body that reads the same
    // is not written. Returns how many messages read differently.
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
                SELECT m.subject, m.from_name, b.mid AS body_mid, b.html, b.text, b.text_format, b.decode_warnings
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
                let storedWarnings = (row["decode_warnings"] as String?) ?? ""
                let losesPart = body.decodeWarnings.contains { $0.contains(Self.attachmentBackedWarning) }
                    && !storedWarnings.contains(Self.attachmentBackedWarning)
                if losesPart || (!showsSomething(html: body.html, text: body.text)
                                 && showsSomething(html: storedHTML, text: storedText)) {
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

    // What the parser warns when it leaves out a body part Gmail stored as an attachment
    static let attachmentBackedWarning = "body part stored as an attachment"

    // Text with a visible character, or HTML that shows text or a picture
    static func showsSomething(html: String?, text: String?) -> Bool {
        func filled(_ s: String?) -> Bool { s?.unicodeScalars.contains { !$0.properties.isWhitespace } ?? false }
        if filled(text) { return true }
        guard let html, filled(html) else { return false }
        return !htmlShowsNothing(html)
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
