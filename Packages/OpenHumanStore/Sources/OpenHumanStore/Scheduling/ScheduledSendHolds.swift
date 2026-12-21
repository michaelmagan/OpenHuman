import Foundation
import GRDB
import OpenHumanCore

// Why: a scheduled reply in a conversation the user sent to Trash or Spam must not go out. Its draft is held instead:
// it stays a draft with its time and Gmail copy unchanged, and it is marked as needing attention, so the send-later
// runner never sees it as due. Moving the conversation back releases it to exactly the schedule it had. When the time
// passed meanwhile it stays held with a reason, so nothing goes out late without the user seeing it first
public enum ScheduledSendHolds {
    public static let trashError = "Not sent: the conversation is in Trash"
    public static let spamError = "Not sent: the conversation is in Spam"
    public static let passedError = "Not sent: the scheduled time passed while the conversation was in Trash or Spam"

    public static func isHold(_ error: String?) -> Bool { error == trashError || error == spamError }

    private struct Change {
        var draft: String
        var tid: Int64
        var state: DraftState
        var lastError: String?
        var newlyHeld: Bool
    }

    /// Holds the scheduled sends of the given conversations that are now in Trash or Spam, and releases the held ones
    /// whose conversation is back. Returns the drafts it newly held.
    @discardableResult
    static func update(tids: Set<Int64>, now: Int64 = nowMillis(), in db: Database) throws -> [DraftID] {
        let changes = try self.changes(tids: tids, now: now, in: db)
        guard !changes.isEmpty else { return [] }
        for change in changes {
            try db.execute(sql: "UPDATE drafts SET state = ?, last_error = ?, updated_at = ? WHERE draft_uuid = ?",
                           arguments: [change.state.rawValue, change.lastError, now, change.draft])
        }
        try ThreadAggregator.refresh(tids: Set(changes.map(\.tid)), in: db)
        return changes.filter(\.newlyHeld).map { DraftID($0.draft) }
    }

    private static func changes(tids: Set<Int64>, now: Int64, in db: Database) throws -> [Change] {
        guard !tids.isEmpty else { return [] }
        let sorted = tids.sorted()
        var out: [Change] = []
        for start in stride(from: 0, to: sorted.count, by: 500) {
            let chunk = sorted[start..<min(start + 500, sorted.count)]
            let rows = try Row.fetchAll(db.cached("""
                SELECT d.draft_uuid, d.tid, d.state, d.send_at, d.last_error,
                    EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0) AS has_mail,
                    EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0
                            AND m.in_trash = 0 AND m.in_spam = 0) AS visible,
                    EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0
                            AND m.in_trash = 0 AND m.in_spam = 1) AS spam
                FROM drafts d
                WHERE d.tid IN (SELECT value FROM json_each(?))
                  AND (d.state = 'scheduled' OR (d.state = 'failed' AND d.last_error IN (?, ?)))
                ORDER BY d.draft_uuid
                """), arguments: [SQLJSON.int64Array(chunk), trashError, spamError])
            for r in rows {
                let uuid: String = r["draft_uuid"]
                let tid: Int64 = r["tid"]
                let scheduled = (r["state"] as String) == DraftState.scheduled.rawValue
                let lastError: String? = r["last_error"]
                let hasMail: Bool = r["has_mail"]
                let visible: Bool = r["visible"]
                // Why: a new message's draft sits in a conversation of its own with no other mail; it is never held
                let hidden = hasMail && !visible
                let reason = (r["spam"] as Bool) ? spamError : trashError
                if hidden {
                    guard scheduled || lastError != reason else { continue }
                    out.append(Change(draft: uuid, tid: tid, state: .failed, lastError: reason, newlyHeld: scheduled))
                } else if !scheduled {
                    let sendAt: Int64? = r["send_at"]
                    let ahead = sendAt.map { $0 > now } ?? false
                    out.append(Change(draft: uuid, tid: tid, state: ahead ? .scheduled : .failed,
                                      lastError: ahead ? nil : passedError, newlyHeld: false))
                }
            }
        }
        return out
    }

    /// Whether any of the given conversations has a scheduled send to hold or a held one to release.
    static func needsUpdate(tids: Set<Int64>, now: Int64, in db: Database) throws -> Bool {
        try !changes(tids: tids, now: now, in: db).isEmpty
    }

    /// The same, for the conversations the given operations change.
    static func update(operations: [OperationID], in db: Database) throws {
        guard !operations.isEmpty else { return }
        let tids = try Int64.fetchAll(db, sql: """
            SELECT DISTINCT m.tid FROM pending_op_messages pom JOIN messages m ON m.mid = pom.mid
            WHERE pom.op_id IN (SELECT value FROM json_each(?))
            """, arguments: [SQLJSON.int64Array(operations.map(\.rawValue))])
        try update(tids: Set(tids), in: db)
    }

    static func threadsWithSchedules(account: Int64, in db: Database) throws -> Set<Int64> {
        let tids = try Int64.fetchAll(db, sql: """
            SELECT DISTINCT tid FROM drafts
            WHERE account_id = ? AND tid IS NOT NULL
              AND (state = 'scheduled' OR (state = 'failed' AND last_error IN (?, ?)))
            """, arguments: [account, trashError, spamError])
        return Set(tids)
    }

    /// Whether this draft is a reply in a conversation that is in Trash or Spam.
    static func inTrashOrSpam(_ id: DraftID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0)
               AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0
                               AND m.in_trash = 0 AND m.in_spam = 0)
            FROM drafts d WHERE d.draft_uuid = ? AND d.tid IS NOT NULL
            """, arguments: [id.rawValue]) ?? false
    }
}

extension MailStore {
    /// Holds this account's scheduled sends whose conversation is in Trash or Spam, also when it was moved there on
    /// another device or in Gmail, and releases held ones whose conversation is back. Returns the drafts it held.
    public func updateScheduledSendHolds(account: AccountID, now: Date) throws -> [DraftID] {
        let a = account.rawValue
        let t = Self.storeMillis(now)
        // Why: every write posts a change, so a pass with nothing to hold or release only reads
        let needed = try read { db in
            let tids = try ScheduledSendHolds.threadsWithSchedules(account: a, in: db)
            return try ScheduledSendHolds.needsUpdate(tids: tids, now: t, in: db)
        }
        guard needed else { return [] }
        return try write { db in
            let tids = try ScheduledSendHolds.threadsWithSchedules(account: a, in: db)
            return try ScheduledSendHolds.update(tids: tids, now: t, in: db)
        }
    }
}
