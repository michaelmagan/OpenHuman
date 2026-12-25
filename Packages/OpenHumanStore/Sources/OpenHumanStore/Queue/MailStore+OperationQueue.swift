import Foundation
import GRDB
import OpenHumanCore

extension MailStore: OperationQueueStoring {
    public func claimReadyOperations(account: AccountID, now: Date, limit: Int, ownerID: String) throws -> [OperationItem] {
        try write { db in
            let t = Self.storeMillis(now)
            let orphans = try Int64.fetchAll(db, sql: """
                SELECT o.op_id FROM pending_operations o JOIN pending_operations d ON d.op_id = o.depends_on
                WHERE o.account_id = ? AND o.status = 'pending' AND d.status IN ('failed', 'cancelled')
                ORDER BY o.op_id
                """, arguments: [account.rawValue])
            for id in orphans {
                try Self.failPermanently(id, code: "dependency_failed", message: "the operation it depends on did not succeed",
                                         countsAttempt: false, in: db)
            }
            try Self.supersedeOlderDraftUploads(account: account.rawValue, in: db)
            try db.execute(sql: """
                UPDATE pending_operations SET claimed_at = ?
                WHERE account_id = ? AND kind = 'send_draft' AND status = 'pending' AND claimed_at IS NULL
                  AND not_before <= ?
                """, arguments: [t, account.rawValue, t])
            let ids = try Int64.fetchAll(db, sql: """
                SELECT o.op_id FROM pending_operations o LEFT JOIN pending_operations d ON d.op_id = o.depends_on
                WHERE o.account_id = ? AND o.status = 'pending' AND o.not_before <= ? AND o.next_retry_at <= ?
                  AND (o.depends_on IS NULL OR d.status = 'succeeded')
                  AND \(Self.notBehindAnOlderOp)
                ORDER BY CASE WHEN o.kind IN (\(Self.priorityKindsSQL)) THEN 0 ELSE 1 END, o.op_id LIMIT ?
                """, arguments: [account.rawValue, t, t, max(limit, 0)])
            guard !ids.isEmpty else { return [] }
            var claimed: [OperationItem] = []
            claimed.reserveCapacity(ids.count)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = ids[start..<min(start + 500, ids.count)]
                let idsJSON = SQLJSON.int64Array(chunk)
                try db.cached("""
                    UPDATE pending_operations
                    SET status = 'in_flight', claimed_by = ?, claimed_at = COALESCE(claimed_at, ?), updated_at = ?
                    WHERE op_id IN (SELECT value FROM json_each(?))
                    """).execute(arguments: [ownerID, t, t, idsJSON])
                claimed += try Row.fetchAll(db.cached("""
                    SELECT * FROM pending_operations WHERE op_id IN (SELECT value FROM json_each(?)) ORDER BY op_id
                    """), arguments: [idsJSON]).map(Self.operationItem)
            }
            // Why: a send or draft save is what a person waits on; it runs before label work claimed with it. Draft ops
            // keep their own order, and label work keeps its order behind them
            let rank = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
            return claimed.sorted { (rank[$0.id.rawValue] ?? 0) < (rank[$1.id.rawValue] ?? 0) }
        }
    }

    public func complete(_ id: OperationID, outcome: OperationOutcome) throws {
        let op = try requireLive(id)
        switch outcome {
        case let .labelCreated(label):
            guard op.kind == .createLabel else { throw Self.mismatch(op, outcome) }
            try upsertLabels([label], account: op.accountID, removeMissing: false)
        case let .labelRenamed(label):
            guard case let .renameLabel(labelID, _) = op.payload, labelID == label.gmailLabelID else {
                throw Self.mismatch(op, outcome)
            }
            try applyRenamedLabel(label, account: op.accountID, finishing: op.id)
        case .labelDeleted:
            guard case let .deleteLabel(labelID) = op.payload else { throw Self.mismatch(op, outcome) }
            try removeLabelLocally(key: labelID.rawValue, account: op.accountID)
        case let .sent(message):
            guard op.kind == .sendDraft else { throw Self.mismatch(op, outcome) }
            _ = try upsertSentCopy(message, account: op.accountID)
        default:
            break
        }
        let finishedDraft = try write { db -> String? in
            var mids = Set<Int64>(), tids = Set<Int64>()
            let finished = try Self.recordCompletion(id, outcome: outcome, mids: &mids, tids: &tids, in: db)
            try LabelOverlay.recompute(mids: mids, in: db)
            try ThreadAggregator.refresh(tids: tids, in: db)
            return finished
        }
        if let finishedDraft { removeDraftDirectory(finishedDraft) }
    }

    /// Completes operations that share one outcome, such as a coalesced group of label changes, in one write
    /// transaction instead of one per operation. Each operation is checked and recorded on its own, so one that is
    /// missing or already finished fails alone. Returns the error for each operation that was not completed.
    public func completeOperations(_ ids: [OperationID], outcome: OperationOutcome) -> [OperationID: any Error] {
        guard ids.count > 1, Self.completesTogether(outcome) else { return completeEach(ids, outcome: outcome) }
        do {
            return try write { db in
                var mids = Set<Int64>(), tids = Set<Int64>()
                var errors: [OperationID: any Error] = [:]
                for id in ids {
                    var opMids = Set<Int64>(), opTids = Set<Int64>()
                    do {
                        try db.inSavepoint {
                            _ = try Self.recordCompletion(id, outcome: outcome, mids: &opMids, tids: &opTids, in: db)
                            return .commit
                        }
                        mids.formUnion(opMids)
                        tids.formUnion(opTids)
                    } catch let error as StoreError {
                        errors[id] = error
                    }
                }
                // Why: both derive their rows from the current state of each message and thread, so one pass after
                // every operation is recorded ends in the same state as one pass after each operation
                try LabelOverlay.recompute(mids: mids, in: db)
                try ThreadAggregator.refresh(tids: tids, in: db)
                return errors
            }
        } catch {
            // Why: a database error rolled back the whole batch; one transaction per operation keeps the old isolation
            return completeEach(ids, outcome: outcome)
        }
    }

    public func fail(_ id: OperationID, code: String, message: String, retryAt: Date?) throws {
        let removed = try write { db -> String? in
            if let retryAt {
                try db.execute(sql: """
                    UPDATE pending_operations
                    SET status = 'pending', attempts = attempts + 1, next_retry_at = ?, claimed_by = NULL,
                        last_error_code = CASE WHEN last_error_code = ? THEN last_error_code ELSE ? END,
                        last_error_message = CASE WHEN last_error_code = ?
                            THEN CAST(last_error_message AS INTEGER) || ' messages done; ' || ? ELSE ? END,
                        updated_at = ?
                    WHERE op_id = ? AND status IN ('pending', 'in_flight')
                    """, arguments: [Self.storeMillis(retryAt), Self.partlyApplied, code, Self.partlyApplied, code,
                                     message, nowMillis(), id.rawValue])
                return nil
            }
            if Self.cancellingCodes.contains(code) {
                return try Self.cancel(id.rawValue, code: code, message: message, in: db)
            }
            try Self.failPermanently(id.rawValue, code: code, message: message, countsAttempt: true, in: db)
            return nil
        }
        if let removed { removeDraftDirectory(removed) }
    }

    public func release(_ id: OperationID, retryAt: Date) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE pending_operations SET status = 'pending', next_retry_at = ?, claimed_by = NULL, updated_at = ?
                WHERE op_id = ? AND status = 'in_flight'
                """, arguments: [Self.storeMillis(retryAt), nowMillis(), id.rawValue])
        }
    }

    public func requeueStaleInFlight(account: AccountID, claimedBefore: Date) throws -> Int {
        let anyInFlight = try read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM pending_operations
                               WHERE account_id = ? AND status = 'in_flight' AND claimed_at < ?)
                """, arguments: [account.rawValue, Self.storeMillis(claimedBefore)]) ?? false
        }
        guard anyInFlight else { return 0 }
        return try write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT o.op_id, o.kind, o.updated_at, o.claimed_by, c.pid FROM pending_operations o
                LEFT JOIN change_feed c ON c.writer_id = o.claimed_by
                WHERE o.account_id = ? AND o.status = 'in_flight' AND o.claimed_at < ?
                ORDER BY o.op_id
                """, arguments: [account.rawValue, Self.storeMillis(claimedBefore)])
            var alive: [Int32: Bool] = [:]
            var requeued = 0
            let leaseStart = nowMillis() - Int64(Self.sendCallLease * 1000)
            for r in rows {
                if (r["claimed_by"] as String?) == writerID { continue }
                if let pid: Int32 = r["pid"] {
                    let live = alive[pid] ?? Self.processIsAlive(pid)
                    alive[pid] = live
                    if live { continue }
                } else if (r["kind"] as String) == OperationKind.sendDraft.rawValue, (r["updated_at"] as Int64) > leaseStart {
                    // Why: a claimer this store cannot see may still be inside drafts.send; a second runner would send
                    // again. The send's last write, just before drafts.send, holds the op for longer than that call
                    // can run.
                    continue
                }
                try db.execute(sql: """
                    UPDATE pending_operations SET status = 'pending', attempts = attempts + 1, claimed_by = NULL, updated_at = ?
                    WHERE op_id = ?
                    """, arguments: [nowMillis(), r["op_id"] as Int64])
                requeued += 1
            }
            return requeued
        }
    }

    public func nextWakeTime(account: AccountID) throws -> Date? {
        try read { db in
            let t = try Int64.fetchOne(db, sql: """
                SELECT MIN(MAX(o.not_before, o.next_retry_at))
                FROM pending_operations o LEFT JOIN pending_operations d ON d.op_id = o.depends_on
                WHERE o.account_id = ? AND o.status = 'pending'
                  AND (o.depends_on IS NULL OR d.status IN ('succeeded', 'failed', 'cancelled'))
                  AND \(Self.notBehindAnOlderOp)
                """, arguments: [account.rawValue])
            return t.map { Self.storeDate(millis: $0) }
        }
    }

    // Why: a later send of a draft reads what its earlier sends may have delivered from their rows, so those rows stay
    // while the draft is neither sent nor discarded; without them an edit could be marked sent with an older copy. An
    // old failed one is retired as cancelled instead, so it leaves the failure counts as it did when it was deleted.
    public func garbageCollectOperations(now: Date) throws {
        try write { db in
            let t = Self.storeMillis(now)
            try EchoGuard.expireAndRefresh(now: t, in: db)
            try db.execute(sql: """
                UPDATE pending_operations SET status = 'cancelled'
                WHERE status = 'failed' AND updated_at < ? AND \(Self.sendOfALiveDraft)
                """, arguments: [t - 7 * 86_400_000])
            try db.execute(sql: """
                DELETE FROM pending_operations
                WHERE ((status IN ('succeeded', 'cancelled') AND updated_at < ?) OR (status = 'failed' AND updated_at < ?))
                  AND NOT EXISTS (SELECT 1 FROM pending_operations d
                                  WHERE d.depends_on = pending_operations.op_id AND d.status IN ('pending', 'in_flight'))
                  AND NOT \(Self.sendOfALiveDraft)
                """, arguments: [t - 3_600_000, t - 7 * 86_400_000])
            try db.execute(sql: """
                DELETE FROM reminders WHERE state <> 'active' AND MAX(set_at, due_at) < ?
                """, arguments: [t - 30 * 86_400_000])
        }
    }
}

extension MailStore {
    // Why: "superseded" is a reminder change another device made first; it ends cancelled, never as a failure
    static let cancellingCodes: Set<String> = ["target_gone", "stale_schedule", "superseded", deletedElsewhere, sentUnrecorded]
    public static let deletedElsewhere = "deleted_elsewhere"
    // Gmail sent the draft, but its sent copy could not be recorded here: the op and the draft end as sent, and the
    // copy arrives with the next sync
    public static let sentUnrecorded = "sent_unrecorded"
    // How long an in-flight send whose claimer cannot be seen is left alone after its last write. It must outlast one
    // drafts.send call with all of its retries (GmailClient.sendDraftDurationLimit).
    public static let sendCallLease: TimeInterval = 3 * 3_600

    // A send_draft row whose draft is neither sent nor discarded: it holds what that send may have delivered
    static let sendOfALiveDraft = """
        (pending_operations.kind = 'send_draft'
         AND EXISTS (SELECT 1 FROM drafts dr
                     WHERE dr.draft_uuid = json_extract(pending_operations.payload_json, '$.draftID')
                       AND dr.state NOT IN ('sent', 'discarded')))
        """

    static let notBehindAnOlderOp = """
        NOT EXISTS (SELECT 1 FROM pending_op_messages mine
                    JOIN pending_op_messages theirs ON theirs.mid = mine.mid AND theirs.op_id < o.op_id
                    JOIN pending_operations older ON older.op_id = theirs.op_id AND older.status IN ('pending', 'in_flight')
                    WHERE mine.op_id = o.op_id)
        """

    func requireLive(_ id: OperationID) throws -> OperationItem {
        guard let op = try read({ db in try Self.operationItem(id: id.rawValue, in: db) }) else {
            throw StoreError.notFound("operation \(id.rawValue)")
        }
        guard op.status == .inFlight || op.status == .pending else {
            throw StoreError.conflict("operation \(id.rawValue) is already \(op.status.rawValue)")
        }
        return op
    }

    // Outcomes whose completion writes only rows of this store; the others first write a label or a sent copy
    static func completesTogether(_ outcome: OperationOutcome) -> Bool {
        switch outcome {
        case .labelsApplied, .messagesReturned: true
        case .draftSaved, .draftDeleted, .sent, .labelCreated, .labelRenamed, .labelDeleted: false
        }
    }

    func completeEach(_ ids: [OperationID], outcome: OperationOutcome) -> [OperationID: any Error] {
        var errors: [OperationID: any Error] = [:]
        for id in ids {
            do { try complete(id, outcome: outcome) } catch { errors[id] = error }
        }
        return errors
    }

    // Records one completion; the caller recomputes the overlay of `mids` and the threads in `tids`
    static func recordCompletion(_ id: OperationID, outcome: OperationOutcome, mids: inout Set<Int64>,
                                 tids: inout Set<Int64>, in db: Database) throws -> String? {
        guard let op = try Self.operationItem(id: id.rawValue, in: db) else {
            throw StoreError.notFound("operation \(id.rawValue)")
        }
        guard op.status == .inFlight || op.status == .pending else {
            throw StoreError.conflict("operation \(id.rawValue) is already \(op.status.rawValue)")
        }
        var finished: String?
        var answered: [(mid: Int64, labels: Set<String>)] = []
        switch outcome {
        case .labelsApplied:
            // Fold the op's delta into server_label_ids so effective labels never revert while the history poll catches up
            guard [.modifyLabels, .trash, .untrash].contains(op.kind) else { throw Self.mismatch(op, outcome) }
            try Self.fold(op, returned: [], mids: &mids, tids: &tids, answered: &answered, in: db)
        case let .messagesReturned(messages):
            guard [.modifyLabels, .trash, .untrash].contains(op.kind) else { throw Self.mismatch(op, outcome) }
            try Self.fold(op, returned: messages, mids: &mids, tids: &tids, answered: &answered, in: db)
        case let .draftSaved(gmailDraftID, gmailMessageID, version, gmailThreadID):
            guard case let .upsertDraft(draftID, _) = op.payload else { throw Self.mismatch(op, outcome) }
            // The upload's request went out after the op was claimed
            let claimedAt = try Int64.fetchOne(db, sql: "SELECT claimed_at FROM pending_operations WHERE op_id = ?",
                                               arguments: [id.rawValue])
            tids.formUnion(try Self.draftSaved(draftID, gmailDraftID: gmailDraftID, gmailMessageID: gmailMessageID,
                                               gmailThreadID: gmailThreadID, version: version, origin: op.origin,
                                               requestedAt: claimedAt, in: db))
        case .draftDeleted:
            guard case let .deleteDraft(draftID, _) = op.payload else { throw Self.mismatch(op, outcome) }
            tids.formUnion(try Self.draftDeleted(draftID, account: op.accountID.rawValue, in: db))
        case let .sent(message):
            guard case let .sendDraft(draftID) = op.payload else { throw Self.mismatch(op, outcome) }
            let tid = try Int64.fetchOne(db, sql: "SELECT tid FROM messages WHERE account_id = ? AND gmail_message_id = ?",
                                         arguments: [op.accountID.rawValue, message.gmailMessageID.rawValue])
            let old = try Int64.fetchOne(db, sql: "SELECT tid FROM drafts WHERE draft_uuid = ?", arguments: [draftID.rawValue])
            try db.execute(sql: """
                UPDATE drafts SET state = 'sent', last_error = NULL, tid = COALESCE(?, tid),
                    gmail_thread_id = ?, gone_check_json = NULL, updated_at = ? WHERE draft_uuid = ?
                """, arguments: [tid, message.gmailThreadID.rawValue, nowMillis(), draftID.rawValue])
            for t in [tid, old].compactMap({ $0 }) { tids.insert(t) }
            finished = draftID.rawValue
        case .labelCreated, .labelRenamed, .labelDeleted:
            break
        }
        for r in try Self.linkedMessages(op: id.rawValue, in: db) { mids.insert(r.mid); tids.insert(r.tid) }
        try db.cached("""
            UPDATE pending_operations SET status = 'succeeded', claimed_by = NULL, updated_at = ? WHERE op_id = ?
            """).execute(arguments: [nowMillis(), id.rawValue])
        if EchoGuard.kinds.contains(op.kind) {
            let resolver = answered.isEmpty ? nil : LabelOverlay.NameResolver(account: op.accountID.rawValue)
            let decoder = answered.isEmpty ? nil : JSONDecoder()
            for copy in answered {
                try EchoGuard.snapshot(mid: copy.mid, account: op.accountID.rawValue, labels: copy.labels,
                                       resolver: resolver, decoder: decoder, in: db)
            }
        } else {
            try db.cached("DELETE FROM pending_op_messages WHERE op_id = ?").execute(arguments: [id.rawValue])
        }
        return finished
    }

    // The labels Gmail last reported on any of these messages, without the pending local overlay
    public func serverLabelIDs(account: AccountID, messages ids: [GmailMessageID]) throws -> Set<GmailLabelID> {
        try read { db in
            var labels = Set<GmailLabelID>()
            for id in ids {
                let stored = try String.fetchOne(db.cached("""
                    SELECT server_label_ids FROM messages WHERE account_id = ? AND gmail_message_id = ?
                    """), arguments: [account.rawValue, id.rawValue]) ?? ""
                for label in stored.split(separator: ",") where !label.isEmpty {
                    labels.insert(GmailLabelID(String(label)))
                }
            }
            return labels
        }
    }

    static func mismatch(_ op: OperationItem, _ outcome: OperationOutcome) -> StoreError {
        .conflict("\(String(describing: outcome).prefix { $0 != "(" }) does not fit a \(op.kind.rawValue) operation")
    }

    static func fold(_ op: OperationItem, returned: [MessageUpsert], mids: inout Set<Int64>, tids: inout Set<Int64>,
                     answered: inout [(mid: Int64, labels: Set<String>)], in db: Database) throws {
        let targets: [GmailMessageID]
        switch op.payload {
        case let .modifyLabels(ids, _, _, _), let .trash(ids), let .untrash(ids): targets = ids
        default: return
        }
        let now = nowMillis()
        let resolver = LabelOverlay.NameResolver(account: op.accountID.rawValue)
        for target in targets {
            guard let row = try Row.fetchOne(db.cached("""
                SELECT mid, tid, server_label_ids FROM messages WHERE account_id = ? AND gmail_message_id = ?
                """), arguments: [op.accountID.rawValue, target.rawValue]) else { continue }
            let mid: Int64 = row["mid"]
            let folded = try LabelOverlay.fold(op.payload, into: row["server_label_ids"],
                                               account: op.accountID.rawValue, resolver: resolver, in: db)
            try db.cached("UPDATE messages SET server_label_ids = ?, updated_at = ? WHERE mid = ?")
                .execute(arguments: [folded, now, mid])
            mids.insert(mid)
            tids.insert(row["tid"])
        }
        for message in returned {
            guard let row = try Row.fetchOne(db.cached("""
                SELECT mid, tid, history_id FROM messages WHERE account_id = ? AND gmail_message_id = ?
                """), arguments: [op.accountID.rawValue, message.gmailMessageID.rawValue]) else { continue }
            let incoming = Int64(clamping: message.historyID.rawValue)
            guard incoming >= (row["history_id"] as Int64) else { continue }
            let labels = Set(message.labelIDs.map(\.rawValue))
            try db.cached("UPDATE messages SET server_label_ids = ?, history_id = ?, updated_at = ? WHERE mid = ?")
                .execute(arguments: [Labels.join(labels), incoming, now, row["mid"] as Int64])
            mids.insert(row["mid"])
            tids.insert(row["tid"])
            answered.append((row["mid"], labels))
        }
    }

    static func draftSaved(_ id: DraftID, gmailDraftID: GmailDraftID, gmailMessageID: GmailMessageID,
                           gmailThreadID: GmailThreadID? = nil, version: Int,
                           origin: OperationOrigin, requestedAt: Int64? = nil, in db: Database) throws -> Set<Int64> {
        guard let r = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue]) else {
            return []
        }
        let row = DraftRow(r)
        var tids = Set(try Int64.fetchAll(db, sql: """
            SELECT tid FROM drafts WHERE account_id = ? AND gmail_draft_id = ? AND draft_uuid <> ? AND tid IS NOT NULL
            """, arguments: [row.account, gmailDraftID.rawValue, row.uuid]))
        if let tid = row.tid { tids.insert(tid) }
        try db.execute(sql: """
            DELETE FROM drafts WHERE account_id = ? AND gmail_draft_id = ? AND draft_uuid <> ?
              AND local_version <= synced_version
            """, arguments: [row.account, gmailDraftID.rawValue, row.uuid])
        try db.execute(sql: "UPDATE drafts SET gmail_draft_id = NULL WHERE account_id = ? AND gmail_draft_id = ? AND draft_uuid <> ?",
                       arguments: [row.account, gmailDraftID.rawValue, row.uuid])
        let dropConflict = row.conflict?.gmailMessageID == gmailMessageID.rawValue
        // Why: the gone acknowledgement covers only the copy the user was told was gone. Once an upload has landed, a
        // later gone answer is about a new copy that may have been sent elsewhere since, so it must not be created
        // again with its schedule. With no digest the next gone answer clears the schedule and says so
        try db.execute(sql: """
            UPDATE drafts SET gmail_draft_id = ?, gmail_message_id = ?, synced_version = MAX(synced_version, ?),
                remote_conflict_json = CASE WHEN ? THEN NULL ELSE remote_conflict_json END,
                synced_digest = CASE WHEN synced_digest = ? THEN NULL ELSE synced_digest END, gmail_seen_at = ?,
                updated_at = ?
            WHERE draft_uuid = ?
            """, arguments: [gmailDraftID.rawValue, gmailMessageID.rawValue, min(version, row.localVersion), dropConflict,
                             DraftRow.goneAcknowledgedDigest, min(requestedAt ?? nowMillis(), nowMillis()), nowMillis(),
                             row.uuid])
        if row.state == .discarded {
            _ = try OpWriter.insert(account: row.account, payload: .deleteDraft(draftID: id, gmailDraftID: gmailDraftID),
                                    origin: origin, coalesceKey: nil, in: db)
            tids.formUnion(try DraftMessages.remove(account: row.account, gmailMessageIDs: [gmailMessageID.rawValue],
                                                    in: db))
        } else if let gmailThreadID {
            // Why: a new draft has no conversation until Gmail names one; without it the Drafts row can't open it
            tids.formUnion(try DraftMessages.link(draft: row.uuid, gmailThreadID: gmailThreadID.rawValue, in: db))
        }
        return tids
    }

    // The Gmail draft is gone: its message goes too, so the conversation leaves Drafts before history sync catches up
    static func draftDeleted(_ id: DraftID, account: Int64, in db: Database) throws -> Set<Int64> {
        guard let r = try Row.fetchOne(db, sql: "SELECT gmail_message_id, tid FROM drafts WHERE draft_uuid = ?",
                                       arguments: [id.rawValue]) else { return [] }
        var tids = try DraftMessages.remove(account: account, gmailMessageIDs: [r["gmail_message_id"] as String?].compactMap { $0 },
                                            in: db)
        if let tid: Int64 = r["tid"] { tids.insert(tid) }
        return tids
    }

    @discardableResult
    static func failPermanently(_ id: Int64, code: String, message: String, countsAttempt: Bool,
                                in db: Database) throws -> Int64 {
        if let failed = try splitFailure(id, code: code, message: message, countsAttempt: countsAttempt, in: db) {
            return failed
        }
        let linked = try linkedMessages(op: id, in: db)
        try db.execute(sql: """
            UPDATE pending_operations
            SET status = 'failed', attempts = attempts + ?, claimed_by = NULL, last_error_code = ?,
                last_error_message = ?, updated_at = ?
            WHERE op_id = ? AND status IN ('pending', 'in_flight')
            """, arguments: [countsAttempt ? 1 : 0, code, message, nowMillis(), id])
        guard db.changesCount == 1 else { return id }
        try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ?", arguments: [id])
        if let op = try operationItem(id: id, in: db) {
            switch op.payload {
            case let .sendDraft(draft):
                try setDraftState(draft, to: .failed, from: [.sending], error: message, in: db)
            case let .upsertDraft(draft, _):
                try db.execute(sql: "UPDATE drafts SET last_error = ?, updated_at = ? WHERE draft_uuid = ?",
                               arguments: [message, nowMillis(), draft.rawValue])
            default:
                break
            }
        }
        try LabelOverlay.recompute(mids: Set(linked.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: Set(linked.map(\.tid)), in: db)
        // Why: a failed trash or spam brings its conversations back, which releases the scheduled replies it held
        try ScheduledSendHolds.update(tids: Set(linked.map(\.tid)), in: db)
        try failDependents(of: id, in: db)
        return id
    }

    @discardableResult
    static func cancel(_ id: Int64, code: String, message: String, in db: Database) throws -> String? {
        let linked = try linkedMessages(op: id, in: db)
        try db.execute(sql: """
            UPDATE pending_operations SET status = 'cancelled', claimed_by = NULL, last_error_code = ?,
                last_error_message = ?, updated_at = ?
            WHERE op_id = ? AND status IN ('pending', 'in_flight')
            """, arguments: [code, message, nowMillis(), id])
        guard db.changesCount == 1 else { return nil }
        try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ?", arguments: [id])
        var removed: String?
        var tids = Set(linked.map(\.tid))
        if let op = try operationItem(id: id, in: db), case let .upsertDraft(draft, _) = op.payload, code == deletedElsewhere {
            let gone = try draftDeletedElsewhere(draft, in: db)
            tids.formUnion(gone.tids)
            removed = gone.removed
        } else if let op = try operationItem(id: id, in: db), case let .sendDraft(draft) = op.payload {
            if code == "target_gone" {
                try setDraftState(draft, to: .discarded, from: [.sending], error: nil, in: db)
                removed = draft.rawValue
            } else if code == sentUnrecorded {
                // Only a draft that was sending is the one that went out; any other keeps its files
                let state = try String.fetchOne(db, sql: "SELECT state FROM drafts WHERE draft_uuid = ?",
                                                arguments: [draft.rawValue])
                try setDraftState(draft, to: .sent, from: [.sending], error: nil, in: db)
                if state == DraftState.sending.rawValue { removed = draft.rawValue }
            } else if code == "stale_schedule" {
                try setDraftState(draft, to: .scheduled, from: [.sending], error: nil, in: db)
            }
        }
        try LabelOverlay.recompute(mids: Set(linked.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        // Why: a cancelled trash or spam leaves its conversations where they were, which releases the scheduled replies
        // it held, as Undo and a failure do
        try ScheduledSendHolds.update(tids: tids, in: db)
        try failDependents(of: id, in: db)
        return removed
    }

    // Why: a save of an unchanged draft whose Gmail copy is gone means it was deleted elsewhere; creating it again
    // would bring back a draft the user deleted. A draft edited since keeps its text and is uploaded again, without a
    // schedule (GoneDrafts.settle). A failed send's kept text is never discarded here.
    static func draftDeletedElsewhere(_ id: DraftID, in db: Database) throws -> (tids: Set<Int64>, removed: String?) {
        guard let r = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue]) else {
            return ([], nil)
        }
        let row = DraftRow(r)
        guard [.editing, .scheduled, .failed].contains(row.state) else { return ([], nil) }
        let tids = Set([row.tid].compactMap { $0 })
        if row.isDirty {
            if case .kept = try GoneDrafts.settle(row, in: db) { return (tids, nil) }
            try db.execute(sql: "UPDATE drafts SET gmail_draft_id = NULL, gmail_message_id = NULL, updated_at = ? WHERE draft_uuid = ?",
                           arguments: [nowMillis(), row.uuid])
            _ = try DraftMutations.enqueueUpsert(try DraftRow.load(id, in: db), origin: row.opOrigin, in: db)
            return (tids, nil)
        }
        if row.state == .failed, isKeptAfterFailedSendError(row.lastError) { return (tids, nil) }
        // Its message is left to history sync: a draft sent from another device can keep its message id
        try db.execute(sql: "UPDATE drafts SET state = 'discarded', updated_at = ? WHERE draft_uuid = ?",
                       arguments: [nowMillis(), row.uuid])
        return (tids, row.uuid)
    }

    static func failDependents(of id: Int64, in db: Database) throws {
        for dependent in try Int64.fetchAll(db, sql: """
            SELECT op_id FROM pending_operations WHERE depends_on = ? AND status = 'pending' ORDER BY op_id
            """, arguments: [id]) {
            try failPermanently(dependent, code: "dependency_failed", message: "the operation it depends on did not succeed",
                                countsAttempt: false, in: db)
        }
    }

    static func setDraftState(_ id: DraftID, to state: DraftState, from: Set<DraftState>, error: String?,
                              in db: Database) throws {
        guard let r = try Row.fetchOne(db, sql: "SELECT state, tid FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue]),
              let current = DraftState(rawValue: r["state"]), from.contains(current) else { return }
        try db.execute(sql: "UPDATE drafts SET state = ?, last_error = ?, updated_at = ? WHERE draft_uuid = ?",
                       arguments: [state.rawValue, error, nowMillis(), id.rawValue])
        if let tid: Int64 = r["tid"] { try ThreadAggregator.refresh(tids: [tid], in: db) }
    }

    static func supersedeOlderDraftUploads(account: Int64, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, payload_json FROM pending_operations
            WHERE account_id = ? AND kind = 'upsert_draft' AND status = 'pending' ORDER BY op_id
            """, arguments: [account])
        guard rows.count > 1 else { return }
        var newest: [String: Int64] = [:]
        var byDraft: [(op: Int64, draft: String)] = []
        for r in rows {
            guard case let .upsertDraft(draft, _) = try OperationPayloadCodec.decode(kind: .upsertDraft, json: r["payload_json"])
            else { continue }
            byDraft.append((r["op_id"], draft.rawValue))
            newest[draft.rawValue] = r["op_id"]
        }
        for entry in byDraft where newest[entry.draft] != entry.op {
            let dependents = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM pending_operations WHERE depends_on = ? AND status IN ('pending', 'in_flight')
                """, arguments: [entry.op]) ?? 0
            if dependents == 0 {
                try cancel(entry.op, code: "superseded", message: "a newer save of the draft is queued", in: db)
            }
        }
    }
}
