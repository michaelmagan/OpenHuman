import Foundation
import GRDB
import OpenHumanCore

enum DraftMessages {
    // Why: a tombstone at the highest history id stops a drafts refresh or backfill writing the message back while
    // the Gmail draft still exists; Gmail gives an edited draft a new message id, so nothing real is hidden
    static let tombstoneHistoryID = Int64.max

    @discardableResult
    static func remove(account: Int64, gmailMessageIDs: [String], in db: Database) throws -> Set<Int64> {
        var seen = Set<String>()
        let ids = gmailMessageIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !ids.isEmpty else { return [] }
        let now = nowMillis()
        var mids: [Int64] = []
        var tids = Set<Int64>()
        for id in ids {
            try db.execute(sql: """
                INSERT INTO deleted_messages (account_id, gmail_message_id, history_id, deleted_at) VALUES (?, ?, ?, ?)
                ON CONFLICT (account_id, gmail_message_id) DO UPDATE SET
                    history_id = max(history_id, excluded.history_id), deleted_at = excluded.deleted_at
                """, arguments: [account, id, tombstoneHistoryID, now])
            guard let row = try Row.fetchOne(db, sql: """
                SELECT mid, tid FROM messages WHERE account_id = ? AND gmail_message_id = ? AND is_draft = 1
                """, arguments: [account, id]) else { continue }
            mids.append(row["mid"])
            tids.insert(row["tid"])
        }
        let ops = try OperationTargets.linkedOperations(mids: mids, in: db)
        for mid in mids { try db.execute(sql: "DELETE FROM messages WHERE mid = ?", arguments: [mid]) }
        _ = try OperationTargets.cancelOrphans(ops, in: db)
        return tids
    }

    static func thread(account: Int64, gmailThreadID: String, in db: Database) throws -> Int64 {
        if let tid = try Int64.fetchOne(db, sql: "SELECT tid FROM threads WHERE account_id = ? AND gmail_thread_id = ?",
                                        arguments: [account, gmailThreadID]) { return tid }
        try db.execute(sql: "INSERT INTO threads (account_id, gmail_thread_id, updated_at) VALUES (?, ?, ?)",
                       arguments: [account, gmailThreadID, nowMillis()])
        return db.lastInsertedRowID
    }

    // Links a draft to the conversation of its Gmail message. Returns the threads to refresh (old and new).
    static func link(draft uuid: String, gmailThreadID: String, in db: Database) throws -> Set<Int64> {
        guard !gmailThreadID.isEmpty,
              let row = try Row.fetchOne(db, sql: "SELECT account_id, tid, gmail_thread_id FROM drafts WHERE draft_uuid = ?",
                                         arguments: [uuid]) else { return [] }
        let tid = try thread(account: row["account_id"], gmailThreadID: gmailThreadID, in: db)
        let oldTid: Int64? = row["tid"]
        guard oldTid != tid || (row["gmail_thread_id"] as String?) != gmailThreadID else { return [] }
        try db.execute(sql: "UPDATE drafts SET tid = ?, gmail_thread_id = ?, updated_at = ? WHERE draft_uuid = ?",
                       arguments: [tid, gmailThreadID, nowMillis(), uuid])
        return Set([tid, oldTid].compactMap { $0 })
    }

    // Drafts saved before their thread was recorded: link them through the synced copy of their Gmail message
    static func relinkUnthreaded(in db: Database) throws -> Set<Int64> {
        let rows = try Row.fetchAll(db, sql: """
            SELECT d.draft_uuid, t.gmail_thread_id FROM drafts d
            JOIN messages m ON m.account_id = d.account_id AND m.gmail_message_id = d.gmail_message_id
            JOIN threads t ON t.tid = m.tid
            WHERE d.tid IS NULL AND d.gmail_message_id IS NOT NULL AND d.state IN ('editing', 'scheduled', 'failed')
            ORDER BY d.draft_uuid
            """)
        var tids = Set<Int64>()
        for r in rows { tids.formUnion(try link(draft: r["draft_uuid"], gmailThreadID: r["gmail_thread_id"], in: db)) }
        return tids
    }
}

extension DraftMutations {
    struct ThreadDiscard {
        var discarded: [DraftID] = []
        var operations: [OperationID] = []
        var removedDirectories: [String] = []
    }

    // Delete in Drafts: every draft in the conversations goes; their other messages stay as they are
    static func discardDrafts(in refs: [ThreadRef], in db: Database) throws -> ThreadDiscard {
        var result = ThreadDiscard()
        var tids = Set<Int64>()
        for (account, accountTids) in try MailStore.byAccount(refs, in: db) {
            try MailStore.requireWritableAccount(account, in: db)
            let a = account.rawValue
            let unique = Array(Set(accountTids)).sorted()
            guard !unique.isEmpty else { continue }
            tids.formUnion(unique)
            let marks = Array(repeating: "?", count: unique.count).joined(separator: ", ")
            let draftMessages = try Row.fetchAll(db, sql: """
                SELECT gmail_message_id, tid FROM messages WHERE account_id = ? AND tid IN (\(marks)) AND is_draft = 1
                ORDER BY tid, internal_date, mid
                """, arguments: StatementArguments([a] + unique))
            let messageIDs = draftMessages.map { $0["gmail_message_id"] as String }
            var args: [any DatabaseValueConvertible] = [a]
            args += unique
            var byMessage = ""
            if !messageIDs.isEmpty {
                byMessage = " OR gmail_message_id IN (\(Array(repeating: "?", count: messageIDs.count).joined(separator: ", ")))"
                args += messageIDs
            }
            let active = try String.fetchAll(db, sql: """
                SELECT draft_uuid FROM drafts
                WHERE account_id = ? AND state IN ('editing', 'scheduled', 'failed') AND (tid IN (\(marks))\(byMessage))
                ORDER BY created_at, draft_uuid
                """, arguments: StatementArguments(args.map { $0.databaseValue }))
            for uuid in active {
                let id = DraftID(uuid)
                let outcome = try discard(id, in: db)
                result.discarded.append(id)
                if let op = outcome.op { result.operations.append(op) }
                if let removed = outcome.uuid { result.removedDirectories.append(removed) }
            }
            var removable: [String] = []
            for message in draftMessages {
                let gmailID: String = message["gmail_message_id"]
                let states = try String.fetchAll(db, sql: "SELECT state FROM drafts WHERE account_id = ? AND gmail_message_id = ?",
                                                 arguments: [a, gmailID])
                // A draft being sent keeps its message: the send decides what happens to it
                if states.contains(DraftState.sending.rawValue) { continue }
                removable.append(gmailID)
                guard states.isEmpty else { continue }
                result.operations.append(try deleteUnknownDraft(account: a, gmailMessageID: gmailID,
                                                                tid: message["tid"], in: db))
            }
            tids.formUnion(try DraftMessages.remove(account: a, gmailMessageIDs: removable, in: db))
        }
        try ThreadAggregator.refresh(tids: tids, in: db)
        return result
    }

    // Why: a Gmail draft synced only as a message has no local draft yet; a discarded stand-in carries the delete, and
    // the drainer looks up the Gmail draft id by the message id
    static func deleteUnknownDraft(account: Int64, gmailMessageID: String, tid: Int64,
                                   in db: Database) throws -> OperationID {
        let uuid = UUID().uuidString
        let now = nowMillis()
        let thread = try String.fetchOne(db, sql: "SELECT gmail_thread_id FROM threads WHERE tid = ?", arguments: [tid])
        try db.execute(sql: """
            INSERT INTO drafts (draft_uuid, account_id, gmail_message_id, tid, gmail_thread_id, state, local_version,
                                synced_version, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, 'discarded', 1, 1, ?, ?)
            """, arguments: [uuid, account, gmailMessageID, tid, thread, now, now])
        let op = try OpWriter.insert(account: account, payload: .deleteDraft(draftID: DraftID(uuid), gmailDraftID: nil),
                                     origin: .app, coalesceKey: nil, in: db)
        return OperationID(rawValue: op)
    }
}

extension MailStore {
    @discardableResult
    public func discardDrafts(in threads: [ThreadRef]) throws -> [DraftID] {
        let result = try write { db in try DraftMutations.discardDrafts(in: threads, in: db) }
        for uuid in result.removedDirectories { removeDraftDirectory(uuid) }
        return result.discarded
    }

    static let draftThreadsRepairTask = "repair.draft-threads.v1"

    func relinkDraftThreadsIfRepairPending() throws {
        let task = Self.draftThreadsRepairTask
        let state: String? = try read { db in
            try String.fetchOne(db, sql: "SELECT state FROM maintenance_tasks WHERE task = ?", arguments: [task])
        }
        if state == "done" { return }
        try write { db in
            try ThreadAggregator.refresh(tids: try DraftMessages.relinkUnthreaded(in: db), in: db)
            try db.execute(sql: """
                INSERT INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, 'done', NULL, ?)
                ON CONFLICT(task) DO UPDATE SET state = 'done', cursor = NULL, updated_at = excluded.updated_at
                """, arguments: [task, nowMillis()])
        }
    }
}
