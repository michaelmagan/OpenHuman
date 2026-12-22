import Foundation
import GRDB
import OpenHumanCore

extension MailStore {
    public func messageKey(_ id: MessageRowID) throws -> (ref: ThreadRef, gmailMessageID: GmailMessageID)? {
        try read { db in try Self.messageKey(mid: id.rawValue, in: db) }
    }

    public func attachmentKey(_ aid: Int64) throws -> (ref: ThreadRef, gmailMessageID: GmailMessageID)? {
        try read { db in try Self.attachmentKey(aid: aid, in: db) }
    }

    static func messageKey(mid: Int64, in db: Database) throws -> (ref: ThreadRef, gmailMessageID: GmailMessageID)? {
        try Row.fetchOne(db, sql: """
            SELECT m.account_id, m.gmail_message_id, t.tid, t.gmail_thread_id
            FROM messages m JOIN threads t ON t.tid = m.tid
            WHERE m.mid = ?
            """, arguments: [mid]).map(key)
    }

    static func attachmentKey(aid: Int64, in db: Database) throws -> (ref: ThreadRef, gmailMessageID: GmailMessageID)? {
        try Row.fetchOne(db, sql: """
            SELECT m.account_id, m.gmail_message_id, t.tid, t.gmail_thread_id
            FROM attachments a JOIN messages m ON m.mid = a.mid JOIN threads t ON t.tid = m.tid
            WHERE a.aid = ?
            """, arguments: [aid]).map(key)
    }

    /// The conversations of these messages, each once, in the order of the first message listed in it. Ids not in the
    /// store are skipped. One query, so a failure over thousands of messages costs one read.
    public func threadRefs(account: AccountID, messages ids: [GmailMessageID]) throws -> [ThreadRef] {
        guard !ids.isEmpty else { return [] }
        let rows = try read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.account_id, m.gmail_message_id, t.tid, t.gmail_thread_id
                FROM messages m JOIN threads t ON t.tid = m.tid
                WHERE m.account_id = ? AND m.gmail_message_id IN (SELECT value FROM json_each(?))
                """, arguments: [account.rawValue, SQLJSON.stringArray(ids.map(\.rawValue))])
        }
        var byMessage: [String: ThreadRef] = [:]
        for row in rows {
            let found = Self.key(row)
            byMessage[found.gmailMessageID.rawValue] = found.ref
        }
        var seen = Set<ThreadRowID>()
        return ids.compactMap { id in
            guard let ref = byMessage[id.rawValue], seen.insert(ref.rowID).inserted else { return nil }
            return ref
        }
    }

    private static func key(_ row: Row) -> (ref: ThreadRef, gmailMessageID: GmailMessageID) {
        let ref = ThreadRef(accountID: AccountID(rawValue: row["account_id"]), rowID: ThreadRowID(rawValue: row["tid"]),
                            gmailThreadID: GmailThreadID(row["gmail_thread_id"] as String))
        return (ref, GmailMessageID(row["gmail_message_id"] as String))
    }
}
