import Foundation
import GRDB
import OpenHumanCore

// Why: a scheduled reply in a conversation the user sent to Trash or Spam must not go out. Its draft is held instead:
// it stays a draft with its time and Gmail copy unchanged, and it is marked as needing attention, so the send-later
// runner never sees it as due. Only moving the conversation back releases it: Undo, Untrash or Not spam, here or seen
// through sync. It is then released to exactly the schedule it had, or, when the time passed meanwhile, kept with a
// reason, so nothing goes out late without the user seeing it first.
//
// A hold records the highest message id in the store when it was made. Every message of the conversation then was in
// Trash or Spam, and a message that arrives later gets a higher id. So the conversation was moved back exactly when a
// message at or below that id is out of Trash and Spam again. A new message the other side sends, which Gmail files in
// the Inbox, does not release the hold, and neither does deleting the conversation (Empty Trash, Delete forever,
// Gmail's purge): with no message left to move back, the draft stays held until the user acts on it.
//
// The marks live in the account's settings, keyed by draft, with the send time they were made for. Rescheduling or
// cancelling the send removes the mark in the same write, so an explicit choice of the user's is never held by an old
// mark, also when it is the same time again. A mark also records when the hold was made: a message moved back predates
// the hold, while a new one, also one SQLite gives a reused id, does not.
public enum ScheduledSendHolds {
    // Why: the marks hold message ids, which mean something only in this store. If account settings are ever synced
    // across devices, this key must stay device-local and be left out of that sync.
    static let marksKey = "scheduled_send_holds"

    struct Mark: Codable, Equatable {
        var mid: Int64
        var sendAt: Int64?
        /// When the hold was made, in store milliseconds. Absent in marks written before it was recorded.
        var at: Int64?
    }

    fileprivate struct Change {
        var draft: String
        var tid: Int64?
        var state: DraftState
        var lastError: String?
        var newlyHeld: Bool
        var cancelOperation: Int64?
    }

    fileprivate struct Plan {
        var changes: [Change] = []
        var marks: [Int64: [String: Mark]] = [:]
        var changedMarks: Set<Int64> = []
        var isEmpty: Bool { changes.isEmpty && changedMarks.isEmpty }
    }

    private static let columns = """
        SELECT d.draft_uuid, d.account_id, d.tid, d.state, d.send_at, d.last_error,
            EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0) AS has_mail,
            EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0
                    AND m.in_trash = 0 AND m.in_spam = 0) AS visible,
            EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0
                    AND m.in_trash = 0 AND m.in_spam = 1) AS spam
        FROM drafts d
        """
    private static let candidate = """
        (d.state IN ('scheduled', 'sending') OR (d.state = 'failed' AND d.last_error IN (SELECT value FROM json_each(?))))
        """

    private static var reasonsJSON: String { SQLJSON.stringArray(ScheduledSendHold.reasons) }

    /// Holds the scheduled sends of the given conversations that are now in Trash or Spam, and releases the held ones
    /// whose conversation was moved back. Returns the drafts it newly held.
    @discardableResult
    static func update(tids: Set<Int64>, now: Int64 = nowMillis(), in db: Database) throws -> [DraftID] {
        let rows = try candidates(tids: tids, in: db)
        let plan = try self.plan(rows, now: now, in: db)
        return try apply(plan, now: now, in: db)
    }

    private static func candidates(tids: Set<Int64>, in db: Database) throws -> [Row] {
        guard !tids.isEmpty else { return [] }
        let sorted = tids.sorted()
        var out: [Row] = []
        for start in stride(from: 0, to: sorted.count, by: 500) {
            let chunk = sorted[start..<min(start + 500, sorted.count)]
            out += try Row.fetchAll(db.cached("""
                \(columns)
                WHERE d.tid IN (SELECT value FROM json_each(?)) AND \(candidate)
                ORDER BY d.draft_uuid
                """), arguments: [SQLJSON.int64Array(chunk), reasonsJSON])
        }
        return out
    }

    // Why: a held draft whose conversation row is gone has no tid any more; its mark still keeps it held
    fileprivate static func candidates(account: Int64, in db: Database) throws -> [Row] {
        let marked = Array(try marks(account: account, in: db).keys)
        return try Row.fetchAll(db.cached("""
            \(columns)
            WHERE d.account_id = ? AND \(candidate)
              AND (d.tid IS NOT NULL OR d.draft_uuid IN (SELECT value FROM json_each(?)))
            ORDER BY d.draft_uuid
            """), arguments: [account, reasonsJSON, SQLJSON.stringArray(marked)])
    }

    fileprivate static func plan(_ rows: [Row], now: Int64, pruneAccount: Int64? = nil, in db: Database) throws -> Plan {
        var plan = Plan()
        if let pruneAccount { plan.marks[pruneAccount] = try marks(account: pruneAccount, in: db) }
        var highest: Int64?
        func highestMessage() throws -> Int64 {
            if let highest { return highest }
            let value = try Int64.fetchOne(db, sql: "SELECT IFNULL(MAX(mid), 0) FROM messages") ?? 0
            highest = value
            return value
        }
        for r in rows {
            let uuid: String = r["draft_uuid"]
            let account: Int64 = r["account_id"]
            let tid: Int64? = r["tid"]
            let state = DraftState(rawValue: r["state"]) ?? .failed
            let sendAt: Int64? = r["send_at"]
            let lastError: String? = r["last_error"]
            let hasMail: Bool = r["has_mail"]
            let visible: Bool = r["visible"]
            if plan.marks[account] == nil { plan.marks[account] = try marks(account: account, in: db) }
            let stored = plan.marks[account]?[uuid]
            let mark = stored.flatMap { $0.sendAt == sendAt ? $0 : nil }
            if stored != nil, mark == nil {
                plan.marks[account]?[uuid] = nil
                plan.changedMarks.insert(account)
            }
            func setMark() throws {
                let mid = try highestMessage()
                plan.marks[account]?[uuid] = Mark(mid: mid, sendAt: sendAt, at: now)
                plan.changedMarks.insert(account)
            }
            // Why: a new message's draft sits in a conversation of its own with no other mail; it is never held
            let hidden = hasMail && !visible
            let reason = (r["spam"] as Bool) ? ScheduledSendHold.spamReason : ScheduledSendHold.trashReason
            switch state {
            case .sending:
                // Why: a send the scheduler queued but the queue has not started yet is stopped like the schedule;
                // once drafts.send may have been issued it is left alone
                guard hidden, let op = try unstartedScheduledSend(uuid, in: db) else { continue }
                plan.changes.append(Change(draft: uuid, tid: tid, state: .failed, lastError: reason, newlyHeld: true,
                                           cancelOperation: op))
                try setMark()
            case .scheduled where mark == nil:
                guard hidden else { continue }
                plan.changes.append(Change(draft: uuid, tid: tid, state: .failed, lastError: reason, newlyHeld: true))
                try setMark()
            default:
                // A held draft, or a scheduled one that a change from Gmail derived back while its mark still holds it
                let scheduled = state == .scheduled
                if hidden {
                    if scheduled || lastError != reason {
                        plan.changes.append(Change(draft: uuid, tid: tid, state: .failed, lastError: reason,
                                                   newlyHeld: false))
                    }
                    if mark == nil { try setMark() }
                } else if let mark, try movedBack(tid: tid, mark: mark, in: db) {
                    let ahead = sendAt.map { $0 > now } ?? false
                    plan.changes.append(Change(draft: uuid, tid: tid, state: ahead ? .scheduled : .failed,
                                               lastError: ahead ? nil : ScheduledSendHold.passedReason,
                                               newlyHeld: false))
                    plan.marks[account]?[uuid] = nil
                    plan.changedMarks.insert(account)
                } else {
                    let kept: String? = hasMail ? (ScheduledSendHold.isHold(lastError) ? lastError : reason)
                        : ScheduledSendHold.deletedReason
                    if scheduled || lastError != kept {
                        plan.changes.append(Change(draft: uuid, tid: tid, state: .failed, lastError: kept,
                                                   newlyHeld: false))
                    }
                }
            }
        }
        if let pruneAccount {
            let present = Set(rows.map { $0["draft_uuid"] as String })
            let current = plan.marks[pruneAccount] ?? [:]
            let kept = current.filter { present.contains($0.key) }
            if kept.count != current.count {
                plan.marks[pruneAccount] = kept
                plan.changedMarks.insert(pruneAccount)
            }
        }
        return plan
    }

    fileprivate static func apply(_ plan: Plan, now: Int64, in db: Database) throws -> [DraftID] {
        guard !plan.isEmpty else { return [] }
        var held: [DraftID] = []
        var tids = Set<Int64>()
        for change in plan.changes {
            if let op = change.cancelOperation {
                try db.execute(sql: """
                    UPDATE pending_operations SET status = 'cancelled', claimed_by = NULL, updated_at = ?
                    WHERE op_id = ? AND kind = 'send_draft' AND status = 'pending' AND attempts = 0 AND claimed_at IS NULL
                    """, arguments: [now, op])
                guard db.changesCount == 1 else { continue }
            }
            try db.execute(sql: "UPDATE drafts SET state = ?, last_error = ?, updated_at = ? WHERE draft_uuid = ?",
                           arguments: [change.state.rawValue, change.lastError, now, change.draft])
            if let tid = change.tid { tids.insert(tid) }
            if change.newlyHeld { held.append(DraftID(change.draft)) }
        }
        for account in plan.changedMarks.sorted() {
            try store(plan.marks[account] ?? [:], account: account, in: db)
        }
        if !tids.isEmpty { try ThreadAggregator.refresh(tids: tids, in: db) }
        return held
    }

    private static func unstartedScheduledSend(_ uuid: String, in db: Database) throws -> Int64? {
        guard let op = try SendMutations.liveSendOp(for: uuid, in: db) else { return nil }
        let unstarted = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM pending_operations WHERE op_id = ? AND origin = 'scheduler'
                           AND status = 'pending' AND attempts = 0 AND claimed_at IS NULL)
            """, arguments: [op]) ?? false
        return unstarted ? op : nil
    }

    private static func movedBack(tid: Int64?, mark: Mark, in db: Database) throws -> Bool {
        guard let tid else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM messages WHERE tid = ? AND is_draft = 0 AND in_trash = 0 AND in_spam = 0
                           AND mid <= ? AND (? IS NULL OR internal_date <= ?))
            """, arguments: [tid, mark.mid, mark.at, mark.at]) ?? false
    }

    /// Removes the draft's mark, when it has one. Scheduling, rescheduling and cancelling call this in the same write,
    /// so the user's new choice starts with no hold.
    static func clearMark(draft uuid: String, account: Int64, in db: Database) throws {
        var current = try marks(account: account, in: db)
        guard current.removeValue(forKey: uuid) != nil else { return }
        try store(current, account: account, in: db)
    }

    static func marks(account: Int64, in db: Database) throws -> [String: Mark] {
        guard let json = try String.fetchOne(db.cached("SELECT value_json FROM settings WHERE scope = ? AND key = ?"),
                                             arguments: [MailStore.scopeString(.account(AccountID(account))), marksKey])
        else { return [:] }
        // Why: an unreadable record must not release anything; the drafts it held stay failed and keep their reason
        return (try? JSONDecoder().decode([String: Mark].self, from: Data(json.utf8))) ?? [:]
    }

    private static func store(_ marks: [String: Mark], account: Int64, in db: Database) throws {
        let scope = SettingScope.account(AccountID(account))
        guard !marks.isEmpty else {
            try db.execute(sql: "DELETE FROM settings WHERE scope = ? AND key = ?",
                           arguments: [MailStore.scopeString(scope), marksKey])
            return
        }
        let data: Data
        do { data = try StoreJSON.encoder.encode(marks) } catch {
            throw StoreError.integrity("setting \(marksKey) is not encodable")
        }
        try MailStore.upsertSetting(scope: scope, key: marksKey, json: String(decoding: data, as: UTF8.self), in: db)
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

    /// Whether the scheduler must not send this draft: its conversation is in Trash or Spam, or a hold still marks it,
    /// also when the conversation was deleted since.
    static func refusesScheduledSend(_ id: DraftID, in db: Database) throws -> Bool {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT d.account_id, d.send_at,
                EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0)
                AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.tid = d.tid AND m.is_draft = 0
                                AND m.in_trash = 0 AND m.in_spam = 0) AS hidden
            FROM drafts d WHERE d.draft_uuid = ?
            """, arguments: [id.rawValue]) else { return false }
        if r["hidden"] as Bool { return true }
        let sendAt: Int64? = r["send_at"]
        let account: Int64 = r["account_id"]
        guard let mark = try marks(account: account, in: db)[id.rawValue] else { return false }
        return mark.sendAt == sendAt
    }
}

extension MailStore {
    /// Holds this account's scheduled sends whose conversation is in Trash or Spam, also when it was moved there on
    /// another device or in Gmail, and releases held ones whose conversation was moved back. Returns the drafts it held.
    public func updateScheduledSendHolds(account: AccountID, now: Date) throws -> [DraftID] {
        let a = account.rawValue
        let t = Self.storeMillis(now)
        // Why: every write posts a change, so a pass with nothing to hold or release only reads
        let needed = try read { db in
            let rows = try ScheduledSendHolds.candidates(account: a, in: db)
            return try !ScheduledSendHolds.plan(rows, now: t, pruneAccount: a, in: db).isEmpty
        }
        guard needed else { return [] }
        return try write { db in
            let rows = try ScheduledSendHolds.candidates(account: a, in: db)
            let plan = try ScheduledSendHolds.plan(rows, now: t, pruneAccount: a, in: db)
            return try ScheduledSendHolds.apply(plan, now: t, in: db)
        }
    }
}
