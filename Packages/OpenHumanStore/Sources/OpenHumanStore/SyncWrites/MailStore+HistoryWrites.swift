import Foundation
import GRDB
import OpenHumanCore

extension MailStore {
    public func deleteMessages(_ ids: [GmailMessageID], account: AccountID, historyID: HistoryID) throws -> UpsertResult {
        try write { db in
            try requireAccount(account, in: db)
            return try Self.deleteRows(ids, account: account, historyID: historyID, in: db)
        }
    }

    public func messageVersions(account: AccountID,
                                gmailThreadIDs: [GmailThreadID]) throws -> [GmailThreadID: [StoredMessageVersion]] {
        try versions(account: account, ids: gmailThreadIDs.map(\.rawValue), sql: """
            SELECT t.gmail_thread_id, m.mid, m.gmail_message_id, m.history_id, m.updated_at, m.sync_generation
            FROM threads t JOIN messages m ON m.tid = t.tid
            WHERE t.account_id = ? AND t.gmail_thread_id IN (SELECT value FROM json_each(?))
            """)
    }

    public func messageVersions(account: AccountID,
                                gmailMessageIDs: [GmailMessageID]) throws -> [GmailThreadID: [StoredMessageVersion]] {
        try versions(account: account, ids: gmailMessageIDs.map(\.rawValue), sql: """
            SELECT t.gmail_thread_id, m.mid, m.gmail_message_id, m.history_id, m.updated_at, m.sync_generation
            FROM messages m JOIN threads t ON t.tid = m.tid
            WHERE m.account_id = ? AND m.gmail_message_id IN (SELECT value FROM json_each(?))
            """)
    }

    private func versions(account: AccountID, ids: [String], sql: String) throws -> [GmailThreadID: [StoredMessageVersion]] {
        guard !ids.isEmpty else { return [:] }
        return try read { db in
            var out: [GmailThreadID: [StoredMessageVersion]] = [:]
            let rawIDs = Array(Set(ids)).sorted()
            for start in stride(from: 0, to: rawIDs.count, by: 500) {
                let chunk = Array(rawIDs[start..<min(start + 500, rawIDs.count)])
                for row in try Row.fetchAll(db.cached(sql), arguments: [account.rawValue, SQLJSON.stringArray(chunk)]) {
                    let thread = GmailThreadID(row["gmail_thread_id"] as String)
                    let history: Int64 = row["history_id"]
                    out[thread, default: []].append(StoredMessageVersion(
                        gmailMessageID: GmailMessageID(row["gmail_message_id"] as String), rowID: row["mid"],
                        historyID: HistoryID(UInt64(max(history, 0))), writtenAt: row["updated_at"],
                        generation: row["sync_generation"]))
                }
            }
            return out
        }
    }

    public func deleteMessagesIfUnchanged(_ versions: [StoredMessageVersion], account: AccountID,
                                          historyID: HistoryID) throws -> UpsertResult {
        try write { db in
            try requireAccount(account, in: db)
            var unchanged: [GmailMessageID] = []
            for version in versions {
                guard let row = try Row.fetchOne(db.cached("""
                    SELECT mid, history_id, updated_at FROM messages WHERE account_id = ? AND gmail_message_id = ?
                    """), arguments: [account.rawValue, version.gmailMessageID.rawValue]) else { continue }
                // Why: a row rewritten or re-created after the snapshot was stored from news newer than the fetch
                guard (row["mid"] as Int64) == version.rowID,
                      (row["history_id"] as Int64) == Int64(clamping: version.historyID.rawValue),
                      (row["updated_at"] as Int64) == version.writtenAt else { continue }
                unchanged.append(version.gmailMessageID)
            }
            return try Self.deleteRows(unchanged, account: account, historyID: historyID, in: db)
        }
    }

    private static func deleteRows(_ ids: [GmailMessageID], account: AccountID, historyID: HistoryID,
                                   in db: Database) throws -> UpsertResult {
        let uniqueIDs = Set(ids).sorted(by: { $0.rawValue < $1.rawValue })
        guard !uniqueIDs.isEmpty else {
            return UpsertResult(inserted: 0, updated: 0, skippedStale: 0, skippedTombstoned: 0,
                                touchedThreads: [], unknownLabelIDs: [])
        }
        let a = account.rawValue
        let h = Int64(clamping: historyID.rawValue)
        let now = nowMillis()
        let encoder = StoreJSON.encoder
        for id in uniqueIDs {
            try db.cached("""
                INSERT INTO deleted_messages (account_id, gmail_message_id, history_id, deleted_at) VALUES (?, ?, ?, ?)
                ON CONFLICT (account_id, gmail_message_id) DO UPDATE SET
                    history_id = max(history_id, excluded.history_id), deleted_at = excluded.deleted_at
                """).execute(arguments: [a, id.rawValue, h, now])
        }
        var tids = Set<Int64>()
        var mids: [Int64] = []
        if uniqueIDs.count == 1, let id = uniqueIDs.first {
            if let row = try Row.fetchOne(db.cached("""
                SELECT mid, tid FROM messages WHERE account_id = ? AND gmail_message_id = ?
                """), arguments: [a, id.rawValue]) {
                mids.append(row["mid"])
                tids.insert(row["tid"])
            }
        } else {
            let rawIDs = uniqueIDs.map(\.rawValue)
            for start in stride(from: 0, to: rawIDs.count, by: 500) {
                let chunk = Array(rawIDs[start..<min(start + 500, rawIDs.count)])
                for row in try Row.fetchAll(db.cached("""
                    SELECT mid, tid FROM messages
                    WHERE account_id = ? AND gmail_message_id IN (SELECT value FROM json_each(?))
                    """), arguments: [a, SQLJSON.stringArray(chunk, encoder: encoder)]) {
                    mids.append(row["mid"])
                    tids.insert(row["tid"])
                }
            }
        }
        if !mids.isEmpty {
            let ops = try OperationTargets.linkedOperations(mids: mids, in: db)
            for start in stride(from: 0, to: mids.count, by: 500) {
                let chunk = mids[start..<min(start + 500, mids.count)]
                try db.cached("DELETE FROM messages WHERE mid IN (SELECT value FROM json_each(?))")
                    .execute(arguments: [SQLJSON.int64Array(chunk)])
            }
            try OperationTargets.cancelOrphans(ops, in: db)
            try ThreadAggregator.refresh(tids: tids, in: db)
        }
        return UpsertResult(inserted: 0, updated: mids.count, skippedStale: 0, skippedTombstoned: 0,
                            touchedThreads: Set(tids.map { ThreadRowID(rawValue: $0) }), unknownLabelIDs: [])
    }

    public func applyLabelDeltas(_ deltas: [LabelDelta], account: AccountID) throws -> UpsertResult {
        try write { db in
            try requireAccount(account, in: db)
            guard !deltas.isEmpty else {
                return UpsertResult(inserted: 0, updated: 0, skippedStale: 0, skippedTombstoned: 0,
                                    touchedThreads: [], unknownLabelIDs: [])
            }
            let a = account.rawValue
            let known = Set(try String.fetchAll(db.cached("SELECT key FROM labels WHERE account_id = ?"), arguments: [a]))
            let now = nowMillis()
            var updated = 0, stale = 0
            var overlayMids = Set<Int64>(), touchedTids = Set<Int64>(), dirtyTids = Set<Int64>()
            var unknown = Set<GmailLabelID>()
            let anyPendingOps = try Bool.fetchOne(db.cached("SELECT EXISTS (SELECT 1 FROM pending_op_messages)")) ?? true
            let guarding = try anyPendingOps && EchoGuard.anyAwaiting(in: db)
            let echoResolver = guarding ? LabelOverlay.NameResolver(account: a) : nil
            let decoder = guarding ? JSONDecoder() : nil
            var echoed = Set<String>()

            struct DeltaRowState {
                var mid: Int64
                var tid: Int64
                var historyID: Int64
                var serverLabelIDs: String
                var labelIDs: String
                var isUnread: Bool
                var isStarred: Bool
                var isDraft: Bool
                var isSent: Bool
                var inTrash: Bool
                var inSpam: Bool
            }

            var states: [String: DeltaRowState] = [:]
            if deltas.count == 1, let first = deltas.first {
                if let row = try Row.fetchOne(db.cached("""
                    SELECT mid, tid, history_id, server_label_ids, label_ids, is_unread, is_starred, is_draft,
                           is_sent, in_trash, in_spam
                    FROM messages WHERE account_id = ? AND gmail_message_id = ?
                    """), arguments: [a, first.gmailMessageID.rawValue]) {
                    states[first.gmailMessageID.rawValue] = DeltaRowState(
                        mid: row["mid"], tid: row["tid"], historyID: row["history_id"],
                        serverLabelIDs: row["server_label_ids"], labelIDs: row["label_ids"],
                        isUnread: row["is_unread"], isStarred: row["is_starred"], isDraft: row["is_draft"],
                        isSent: row["is_sent"], inTrash: row["in_trash"], inSpam: row["in_spam"])
                }
            } else {
                let encoder = StoreJSON.encoder
                var seen = Set<String>()
                let uniqueIDs = deltas.map(\.gmailMessageID.rawValue).filter { seen.insert($0).inserted }
                states.reserveCapacity(uniqueIDs.count)
                for start in stride(from: 0, to: uniqueIDs.count, by: 500) {
                    let chunk = Array(uniqueIDs[start..<min(start + 500, uniqueIDs.count)])
                    for row in try Row.fetchAll(db.cached("""
                        SELECT gmail_message_id, mid, tid, history_id, server_label_ids, label_ids, is_unread,
                               is_starred, is_draft, is_sent, in_trash, in_spam
                        FROM messages WHERE account_id = ? AND gmail_message_id IN (SELECT value FROM json_each(?))
                        """), arguments: [a, SQLJSON.stringArray(chunk, encoder: encoder)]) {
                        let gid: String = row["gmail_message_id"]
                        states[gid] = DeltaRowState(
                            mid: row["mid"], tid: row["tid"], historyID: row["history_id"],
                            serverLabelIDs: row["server_label_ids"], labelIDs: row["label_ids"],
                            isUnread: row["is_unread"], isStarred: row["is_starred"], isDraft: row["is_draft"],
                            isSent: row["is_sent"], inTrash: row["in_trash"], inSpam: row["in_spam"])
                    }
                }
            }

            for d in deltas {
                let gid = d.gmailMessageID.rawValue
                guard var state = states[gid] else { continue }
                let incoming = Int64(clamping: d.historyID.rawValue)
                if incoming < state.historyID {
                    stale += 1
                    continue
                }
                var labels = Labels.split(state.serverLabelIDs)
                if let full = d.fullSetIfKnown {
                    labels = Set(full.map(\.rawValue))
                } else {
                    labels.formUnion(d.added.map(\.rawValue))
                    labels.subtract(d.removed.map(\.rawValue))
                }
                for id in labels where !known.contains(id) { unknown.insert(GmailLabelID(id)) }
                let mid = state.mid
                let joined = Labels.join(labels)
                let serverChanged = joined != state.serverLabelIDs
                let historyChanged = incoming != state.historyID
                var threadDirty = serverChanged || historyChanged

                if !anyPendingOps {
                    let unread = labels.contains("UNREAD"), starred = labels.contains("STARRED")
                    let draft = labels.contains("DRAFT"), sent = labels.contains("SENT")
                    let trash = labels.contains("TRASH"), spam = labels.contains("SPAM")
                    let effectiveChanged = joined != state.labelIDs
                        || unread != state.isUnread || starred != state.isStarred
                        || draft != state.isDraft || sent != state.isSent
                        || trash != state.inTrash || spam != state.inSpam
                    if serverChanged || historyChanged || effectiveChanged {
                        try db.cached("""
                            UPDATE messages
                            SET server_label_ids = ?, label_ids = ?, is_unread = ?, is_starred = ?, is_draft = ?,
                                is_sent = ?, in_trash = ?, in_spam = ?, history_id = ?, updated_at = ?
                            WHERE mid = ?
                            """).execute(arguments: [joined, joined, unread, starred, draft, sent, trash, spam,
                                                     incoming, now, mid])
                        state.serverLabelIDs = joined
                        state.labelIDs = joined
                        state.isUnread = unread; state.isStarred = starred; state.isDraft = draft
                        state.isSent = sent; state.inTrash = trash; state.inSpam = spam
                        state.historyID = incoming
                        states[gid] = state
                        threadDirty = true
                    }
                } else {
                    if serverChanged || historyChanged {
                        try db.cached("""
                            UPDATE messages SET server_label_ids = ?, history_id = ?, updated_at = ? WHERE mid = ?
                            """).execute(arguments: [joined, incoming, now, mid])
                        state.serverLabelIDs = joined
                        state.historyID = incoming
                        states[gid] = state
                    }
                    if guarding {
                        if try EchoGuard.record(mid: mid, account: a, historyID: incoming,
                                                added: Set(d.added.map(\.rawValue)), removed: Set(d.removed.map(\.rawValue)),
                                                used: &echoed, resolver: echoResolver, decoder: decoder, in: db) {
                            threadDirty = true
                        }
                    }
                    overlayMids.insert(mid)
                    threadDirty = true
                }
                updated += 1
                touchedTids.insert(state.tid)
                if threadDirty { dirtyTids.insert(state.tid) }
            }
            try LabelOverlay.recompute(mids: overlayMids, in: db)
            try ThreadAggregator.refresh(tids: dirtyTids, in: db)
            return UpsertResult(inserted: 0, updated: updated, skippedStale: stale, skippedTombstoned: 0,
                                touchedThreads: Set(touchedTids.map { ThreadRowID(rawValue: $0) }), unknownLabelIDs: unknown)
        }
    }
}
