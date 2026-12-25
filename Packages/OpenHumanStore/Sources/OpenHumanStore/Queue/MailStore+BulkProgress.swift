// A label, trash or untrash op over many messages runs in chunks. Each finished chunk is recorded here, so a retry
// continues with the messages still to do, and a failure brings back only the messages Gmail did not change.
import Foundation
import GRDB
import OpenHumanCore

extension MailStore {
    /// Marks a live op that Gmail has already applied to some of its messages. Undo then queues the inverse instead
    /// of cancelling the op, because cancelling would leave those messages changed in Gmail.
    public static let partlyApplied = "partly_applied"

    /// Ops a person waits on: they claim ahead of label work, and bulk label work stops between chunks for them.
    static let priorityKinds: [OperationKind] = [.sendDraft, .upsertDraft, .deleteDraft]

    static let priorityKindsSQL = priorityKinds.map { "'\($0.rawValue)'" }.joined(separator: ", ")

    /// Records that Gmail applied a live label, trash or untrash op to `done` of its messages. Their change is folded
    /// into the labels Gmail reported, and the op keeps only the messages still to do. The op stays linked to every
    /// message, so the list keeps showing the whole change while the rest runs.
    public func recordProgress(_ id: OperationID, done: [GmailMessageID]) throws {
        guard !done.isEmpty else { return }
        try write { db in
            guard let op = try Self.operationItem(id: id.rawValue, in: db), op.status == .inFlight || op.status == .pending,
                  let targets = Self.targetIDs(of: op.payload) else { return }
            let doneSet = Set(done.map(\.rawValue))
            let finished = targets.filter { doneSet.contains($0.rawValue) }
            guard !finished.isEmpty else { return }
            let remaining = targets.filter { !doneSet.contains($0.rawValue) }
            var mids = Set<Int64>(), tids = Set<Int64>()
            var answered: [(mid: Int64, labels: Set<String>)] = []
            var applied = op
            applied.payload = Self.payload(op.payload, ids: finished)
            try Self.fold(applied, returned: [], mids: &mids, tids: &tids, answered: &answered, in: db)
            let before = op.lastErrorCode == Self.partlyApplied ? op.lastErrorMessage.flatMap(Self.doneCount) ?? 0 : 0
            try db.execute(sql: """
                UPDATE pending_operations SET payload_json = ?, last_error_code = ?, last_error_message = ?, updated_at = ?
                WHERE op_id = ?
                """, arguments: [OperationPayloadCodec.encode(Self.payload(op.payload, ids: remaining)), Self.partlyApplied,
                                 "\(before + finished.count) messages done", nowMillis(), id.rawValue])
            try LabelOverlay.recompute(mids: mids, in: db)
            try ThreadAggregator.refresh(tids: tids, in: db)
        }
    }

    /// Whether a send or draft op is ready to run now; bulk label work hands the queue to it between chunks.
    public func hasReadyPriorityOperation(account: AccountID, now: Date) throws -> Bool {
        try read { db in
            let t = Self.storeMillis(now)
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM pending_operations o LEFT JOIN pending_operations d ON d.op_id = o.depends_on
                               WHERE o.account_id = ? AND o.status = 'pending' AND o.kind IN (\(Self.priorityKindsSQL))
                                 AND o.not_before <= ? AND o.next_retry_at <= ?
                                 AND (o.depends_on IS NULL OR d.status = 'succeeded')
                                 AND \(Self.notBehindAnOlderOp))
                """, arguments: [account.rawValue, t, t]) ?? false
        }
    }

    /// Fails an op for good and returns the row that holds the failure. An op Gmail already applied to some of its
    /// messages is split: it ends succeeded for those, and a new failed row holds only the messages left, so the
    /// failure notice counts and offers to retry only those.
    @discardableResult
    public func failOperation(_ id: OperationID, code: String, message: String) throws -> OperationID {
        if Self.cancellingCodes.contains(code) {
            try fail(id, code: code, message: message, retryAt: nil)
            return id
        }
        return try write { db in
            OperationID(rawValue: try Self.failPermanently(id.rawValue, code: code, message: message, countsAttempt: true,
                                                           in: db))
        }
    }

    /// The messages a label, trash or untrash op still has to change; nil for other kinds.
    public static func targetIDs(of payload: OperationPayload) -> [GmailMessageID]? {
        switch payload {
        case let .modifyLabels(ids, _, _, _), let .trash(ids), let .untrash(ids): ids
        case .upsertDraft, .deleteDraft, .sendDraft, .createLabel, .renameLabel, .deleteLabel: nil
        }
    }

    static func payload(_ payload: OperationPayload, ids: [GmailMessageID]) -> OperationPayload {
        switch payload {
        case let .modifyLabels(_, add, remove, names): .modifyLabels(ids: ids, add: add, remove: remove, addNames: names)
        case .trash: .trash(ids: ids)
        case .untrash: .untrash(ids: ids)
        case .upsertDraft, .deleteDraft, .sendDraft, .createLabel, .renameLabel, .deleteLabel: payload
        }
    }

    static func doneCount(_ message: String) -> Int? {
        Int(message.prefix { $0.isNumber })
    }

    /// Splits a failing op that recorded progress: returns the id of a new failed row holding the messages left, or
    /// nil when the op recorded none and fails whole. Done messages are the linked ones the op no longer lists
    /// (recordProgress took them out and marked the op; a retry keeps that mark).
    static func splitFailure(_ id: Int64, code: String, message: String, countsAttempt: Bool,
                             in db: Database) throws -> Int64? {
        guard let op = try operationItem(id: id, in: db), op.status == .inFlight || op.status == .pending,
              op.lastErrorCode == partlyApplied, let remaining = targetIDs(of: op.payload) else { return nil }
        let left = Set(remaining.map(\.rawValue))
        var done: [GmailMessageID] = [], doneMids: [Int64] = [], leftMids: [(mid: Int64, tid: Int64)] = []
        for row in try Row.fetchAll(db.cached("""
            SELECT m.mid, m.tid, m.gmail_message_id FROM pending_op_messages pom JOIN messages m ON m.mid = pom.mid
            WHERE pom.op_id = ? ORDER BY m.mid
            """), arguments: [id]) {
            let gmailID: String = row["gmail_message_id"]
            if left.contains(gmailID) {
                leftMids.append((row["mid"], row["tid"]))
            } else {
                done.append(GmailMessageID(gmailID))
                doneMids.append(row["mid"])
            }
        }
        guard !done.isEmpty else { return nil }
        let now = nowMillis()
        try db.execute(sql: """
            INSERT INTO pending_operations (account_id, kind, payload_json, status, attempts, not_before, next_retry_at,
                                            coalesce_key, origin, last_error_code, last_error_message, created_at,
                                            updated_at)
            SELECT account_id, kind, ?, 'failed', attempts + ?, not_before, next_retry_at, coalesce_key, origin, ?, ?,
                   created_at, ?
            FROM pending_operations WHERE op_id = ?
            """, arguments: [OperationPayloadCodec.encode(op.payload), countsAttempt ? 1 : 0, code, message, now, id])
        let failed = db.lastInsertedRowID
        // The original keeps its place in the queue's order, so the overlay still applies it before later changes
        try db.execute(sql: """
            UPDATE pending_operations SET payload_json = ?, status = 'succeeded', claimed_by = NULL, last_error_code = NULL,
                last_error_message = NULL, updated_at = ?
            WHERE op_id = ?
            """, arguments: [OperationPayloadCodec.encode(payload(op.payload, ids: done)), now, id])
        let unlink = try db.cached("DELETE FROM pending_op_messages WHERE op_id = ? AND mid = ?")
        for entry in leftMids { try unlink.execute(arguments: [id, entry.mid]) }
        try dropFromDependents(of: id, ids: left, failed: failed, in: db)
        try LabelOverlay.recompute(mids: Set(leftMids.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: Set(leftMids.map(\.tid)), in: db)
        try ScheduledSendHolds.update(tids: Set(leftMids.map(\.tid)), in: db)
        return failed
    }

    // Why: an op that follows the split one (the Inbox step after an untrash) must not act on the messages that
    // failed; it still runs for the others. Its part for the failed messages fails with them, as a follower of the
    // new failed row, so a retry of that row restores what the change meant to restore
    private static func dropFromDependents(of id: Int64, ids: Set<String>, failed: Int64, in db: Database) throws {
        for dependent in try Int64.fetchAll(db, sql: """
            SELECT op_id FROM pending_operations WHERE depends_on = ? AND status = 'pending' ORDER BY op_id
            """, arguments: [id]) {
            guard let op = try operationItem(id: dependent, in: db), let targets = targetIDs(of: op.payload) else { continue }
            let kept = targets.filter { !ids.contains($0.rawValue) }
            guard kept.count != targets.count else { continue }
            if kept.isEmpty {
                try db.execute(sql: "UPDATE pending_operations SET depends_on = ? WHERE op_id = ?",
                               arguments: [failed, dependent])
                try failPermanently(dependent, code: "dependency_failed",
                                    message: "the operation it depends on did not succeed", countsAttempt: false, in: db)
                continue
            }
            let dropped = targets.filter { ids.contains($0.rawValue) }
            try db.execute(sql: """
                INSERT INTO pending_operations (account_id, kind, payload_json, status, attempts, not_before, next_retry_at,
                                                depends_on, coalesce_key, origin, last_error_code, last_error_message,
                                                created_at, updated_at)
                SELECT account_id, kind, ?, 'failed', attempts, not_before, next_retry_at, ?, coalesce_key, origin,
                       'dependency_failed', 'the operation it depends on did not succeed', created_at, ?
                FROM pending_operations WHERE op_id = ?
                """, arguments: [OperationPayloadCodec.encode(payload(op.payload, ids: dropped)), failed, nowMillis(),
                                 dependent])
            try db.execute(sql: "UPDATE pending_operations SET payload_json = ?, updated_at = ? WHERE op_id = ?",
                           arguments: [OperationPayloadCodec.encode(payload(op.payload, ids: kept)), nowMillis(), dependent])
            var mids = Set<Int64>(), tids = Set<Int64>()
            let sorted = ids.sorted()
            for start in stride(from: 0, to: sorted.count, by: 500) {
                let chunk = Array(sorted[start..<min(start + 500, sorted.count)])
                for row in try Row.fetchAll(db.cached("""
                    SELECT m.mid, m.tid FROM pending_op_messages pom JOIN messages m ON m.mid = pom.mid
                    WHERE pom.op_id = ? AND m.account_id = ? AND m.gmail_message_id IN (SELECT value FROM json_each(?))
                    """), arguments: [dependent, op.accountID.rawValue, SQLJSON.stringArray(chunk)]) {
                    mids.insert(row["mid"]); tids.insert(row["tid"])
                }
            }
            let unlink = try db.cached("DELETE FROM pending_op_messages WHERE op_id = ? AND mid = ?")
            for mid in mids { try unlink.execute(arguments: [dependent, mid]) }
            try LabelOverlay.recompute(mids: mids, in: db)
            try ThreadAggregator.refresh(tids: tids, in: db)
        }
    }
}
