import Foundation
import GRDB
import OpenHumanCore

extension MailStore {
    private static let originHeader = "X-OpenHuman-Origin"
    static let draftSeenRefreshMillis: Int64 = 300_000

    // Returns the drafts whose scheduled send (or send) the reconcile stopped, with the error each was left with.
    // `listedAt`: when the drafts listing was requested, so the time a draft is recorded as seen comes before Gmail
    // answered, not after the refresh got here
    @discardableResult
    public func reconcileRemoteDrafts(_ drafts: [RemoteDraftUpsert], account: AccountID, complete: Bool,
                                      listedAt: Date?) throws -> [StoppedDraftSend] {
        let (discarded, stopped) = try write { db -> ([String], [StoppedDraftSend]) in
            var stopped: [StoppedDraftSend] = []
            try requireAccount(account, in: db)
            let a = account.rawValue
            let now = nowMillis()
            let seenAt = min(listedAt.map { Self.storeMillis($0) } ?? now, now)
            let context = try AggregationContext.load(account: a, in: db)
            let agentKey = context.keyByName[OHGmailLabels.agent]
            let creationInFlight = try Self.draftCreationInFlight(account: a, in: db)
            var tids = Set<Int64>()
            var discarded: [String] = []
            var seen = Set<String>()

            for remote in drafts {
                seen.insert(remote.gmailDraftID.rawValue)
                let messageLabels = try Self.messageLabelKeys(account: a, gmailMessageID: remote.gmailMessageID.rawValue, in: db)
                let names = context.names(of: messageLabels)
                let hasAgentMarker = DraftRowCodec.header(Self.originHeader, in: remote.extraHeaders) != nil
                    || (agentKey.map { messageLabels.contains($0) } ?? false)
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT * FROM drafts WHERE account_id = ? AND gmail_draft_id = ?
                    """, arguments: [a, remote.gmailDraftID.rawValue]) else {
                    if creationInFlight { continue }
                    // Why: deleted here while its Gmail delete is still queued; the delete removes it from Gmail
                    if try Self.deletedLocally(account: a, gmailMessageID: remote.gmailMessageID.rawValue, in: db) { continue }
                    tids.insert(try insertRemoteDraft(remote, account: account, labelNames: names,
                                                      agentLabel: agentKey.map { messageLabels.contains($0) } ?? false,
                                                      now: now, seenAt: seenAt, in: db))
                    continue
                }
                let uuid: String = row["draft_uuid"]
                // Why: a later check for a copy sent from another Gmail client needs the last time the draft was known
                // to exist, after sync has removed its message row. Recorded at most every few minutes
                if (row["gmail_seen_at"] as Int64?).map({ $0 < seenAt - Self.draftSeenRefreshMillis }) ?? true {
                    try db.execute(sql: "UPDATE drafts SET gmail_seen_at = ? WHERE draft_uuid = ?", arguments: [seenAt, uuid])
                }
                guard let state = DraftState(rawValue: row["state"]), [.editing, .scheduled, .failed].contains(state)
                else { continue }
                let dirty = (row["local_version"] as Int) > (row["synced_version"] as Int)
                let changed = (row["gmail_message_id"] as String?) != remote.gmailMessageID.rawValue
                if let tid: Int64 = row["tid"] { tids.insert(tid) }
                // Why: our own upload leaves the message id unchanged, so a draft saved before its conversation was
                // known is linked here
                if !changed, (row["tid"] as Int64?) == nil || (row["gmail_thread_id"] as String?) != remote.gmailThreadID.rawValue {
                    tids.formUnion(try DraftMessages.link(draft: uuid, gmailThreadID: remote.gmailThreadID.rawValue, in: db))
                }

                if dirty {
                    guard changed, try !Self.upsertInFlight(draft: uuid, in: db) else { continue }
                    let conflict = DraftRowCodec.RemoteConflict(content: remote.content, extraHeaders: remote.extraHeaders,
                                                                gmailMessageID: remote.gmailMessageID.rawValue)
                    let json = DraftRowCodec.conflict(conflict)
                    if json != (row["remote_conflict_json"] as String?) {
                        try db.execute(sql: "UPDATE drafts SET remote_conflict_json = ?, updated_at = ? WHERE draft_uuid = ?",
                                       arguments: [json, now, uuid])
                    }
                    continue
                }

                // Why: our own upload has replaced the Gmail message but is not recorded yet; the next refresh decides
                if changed, try Self.upsertInFlight(draft: uuid, in: db) { continue }
                var sets: [(String, DatabaseValue)] = []
                if changed {
                    let tid = try threadRow(account: account, thread: remote.gmailThreadID, now: now, in: db)
                    tids.insert(tid)
                    let current = ScheduleDerivation.DraftSchedule(state: state, sendAt: row["send_at"],
                                                                   lastError: row["last_error"])
                    var schedule = try ScheduleDerivation.deriveScheduledSend(.init(
                        isDirty: false, current: current,
                        header: DraftRowCodec.header(OHGmailLabels.sendAtHeader, in: remote.extraHeaders),
                        labelNames: names, remoteChanged: true))
                    // Why: a send held because Gmail's copy changed stays held with the new text, so nothing sends
                    // (or schedules again) until the user has seen it
                    if state == .failed, current.lastError == Self.remoteChangedSendError { schedule = current }
                    sets += Self.contentColumns(remote.content) + [
                        ("gmail_message_id", remote.gmailMessageID.rawValue.databaseValue),
                        ("gmail_thread_id", remote.gmailThreadID.rawValue.databaseValue),
                        ("tid", tid.databaseValue),
                        ("extra_headers_json", DraftRowCodec.headers(remote.extraHeaders).databaseValue),
                        ("remote_conflict_json", DatabaseValue.null),
                        ("state", schedule.state.rawValue.databaseValue),
                        ("send_at", schedule.sendAt.databaseValue),
                        ("last_error", schedule.lastError.databaseValue),
                    ]
                }
                if !changed, remote.repairsDegradedBody {
                    // Why: content is otherwise written only when the message id changes, and this copy was stored
                    // without a body part under the id Gmail still has; the schedule and state stay as they are
                    sets += Self.contentColumns(remote.content)
                }
                if (row["review_state"] as String) == DraftReviewState.pending.rawValue && !hasAgentMarker {
                    sets.append(("review_state", DraftReviewState.approved.rawValue.databaseValue))
                }
                var changes = sets.filter { (row[$0.0] as DatabaseValue) != $0.1 }
                guard !changes.isEmpty else { continue }
                // Why: an open composer and a saver holding the old version must see that the content was replaced
                let contentNames = Set(Self.contentColumns(remote.content).map(\.0))
                if changes.contains(where: { contentNames.contains($0.0) }) {
                    let version = (row["local_version"] as Int) + 1
                    changes += [("local_version", version.databaseValue), ("synced_version", version.databaseValue)]
                }
                var args = StatementArguments(changes.map(\.1))
                args += [now, uuid]
                try db.execute(sql: "UPDATE drafts SET \(changes.map { "\($0.0) = ?" }.joined(separator: ", ")), updated_at = ? WHERE draft_uuid = ?",
                               arguments: args)
            }

            if complete {
                for row in try Row.fetchAll(db, sql: """
                    SELECT draft_uuid, gmail_draft_id, tid, local_version, synced_version, state, last_error FROM drafts
                    WHERE account_id = ? AND gmail_draft_id IS NOT NULL AND state IN ('editing', 'scheduled', 'failed')
                    """, arguments: [a]) where !seen.contains(row["gmail_draft_id"]) {
                    // Its Gmail ids stay: "Send again" looks for the old draft's sent copy before creating it again
                    if Self.keptAfterFailedSend(row) { continue }
                    let uuid: String = row["draft_uuid"]
                    if let tid: Int64 = row["tid"] { tids.insert(tid) }
                    if (row["local_version"] as Int) > (row["synced_version"] as Int) {
                        // A row whose only unsynced change is its schedule was most likely sent or deleted elsewhere
                        switch try GoneDrafts.settle(try DraftRow.load(DraftID(uuid), in: db), in: db) {
                        case .kept(let stoppedASend):
                            if stoppedASend {
                                stopped.append(StoppedDraftSend(draft: DraftID(uuid), error: Self.gmailDraftGoneSendError))
                            }
                            continue
                        case .recreate(unscheduled: true):
                            stopped.append(StoppedDraftSend(draft: DraftID(uuid), error: Self.goneDraftUnscheduledError))
                        case .recreate(unscheduled: false), .notDirty:
                            break
                        }
                        try db.execute(sql: """
                            UPDATE drafts SET gmail_draft_id = NULL, gmail_message_id = NULL, updated_at = ? WHERE draft_uuid = ?
                            """, arguments: [now, uuid])
                        // Why: the row stays dirty, and a change made here (its schedule cleared) must reach Gmail even
                        // when no upload was queued. A running or retrying upload reads the row again and is left alone
                        if try !Self.upsertRunning(draft: uuid, in: db) {
                            let current = try DraftRow.load(DraftID(uuid), in: db)
                            _ = try DraftMutations.enqueueUpsert(current, origin: current.opOrigin, in: db)
                        }
                    } else {
                        try db.execute(sql: "UPDATE drafts SET state = 'discarded', updated_at = ? WHERE draft_uuid = ?",
                                       arguments: [now, uuid])
                        discarded.append(uuid)
                    }
                }
            }
            try ThreadAggregator.refresh(tids: tids, in: db)
            return (discarded, stopped)
        }
        if bumpsChangeFeed {
            for uuid in discarded where !uuid.isEmpty && !uuid.contains("/") && !uuid.contains("..") {
                try? FileManager.default.removeItem(at: location.draftsDirectory.appendingPathComponent(uuid, isDirectory: true))
            }
        }
        return stopped
    }

    // Why: a send that failed after its Gmail draft may have gone left the user's text here, which may be the only copy
    private static func keptAfterFailedSend(_ row: Row) -> Bool {
        (row["state"] as String) == DraftState.failed.rawValue && isKeptAfterFailedSendError(row["last_error"])
    }

    private func insertRemoteDraft(_ remote: RemoteDraftUpsert, account: AccountID, labelNames: [String],
                                   agentLabel: Bool, now: Int64, seenAt: Int64, in db: Database) throws -> Int64 {
        let a = account.rawValue
        let tid = try threadRow(account: account, thread: remote.gmailThreadID, now: now, in: db)
        let originHeader = DraftRowCodec.header(Self.originHeader, in: remote.extraHeaders)?
            .trimmingCharacters(in: .whitespaces).lowercased()
        let origin: DraftOrigin = originHeader == "agent" ? .agent : (originHeader == "cli" ? .cli : .user)
        let review: DraftReviewState = (origin != .user || agentLabel) ? .pending : .none
        let inReplyTo = DraftRowCodec.header("In-Reply-To", in: remote.extraHeaders)
            .map(AttachmentRows.stripBrackets).flatMap { $0.isEmpty ? nil : $0 }
        let replyTo = try inReplyTo.flatMap {
            try String.fetchOne(db, sql: """
                SELECT gmail_message_id FROM messages WHERE account_id = ? AND rfc822_message_id = ? ORDER BY internal_date DESC LIMIT 1
                """, arguments: [a, $0])
        }
        let schedule = try ScheduleDerivation.deriveScheduledSend(.init(
            isDirty: false, current: .init(state: .editing, sendAt: nil, lastError: nil),
            header: DraftRowCodec.header(OHGmailLabels.sendAtHeader, in: remote.extraHeaders), labelNames: labelNames))
        let columns: [(String, DatabaseValue)] = [
            ("draft_uuid", UUID().uuidString.databaseValue), ("account_id", a.databaseValue),
            ("gmail_draft_id", remote.gmailDraftID.rawValue.databaseValue),
            ("gmail_message_id", remote.gmailMessageID.rawValue.databaseValue), ("tid", tid.databaseValue),
            ("gmail_thread_id", remote.gmailThreadID.rawValue.databaseValue),
            ("compose_mode", (inReplyTo == nil ? ComposeMode.new : .reply).rawValue.databaseValue),
            ("reply_to_gmail_message_id", replyTo.databaseValue),
            ("extra_headers_json", DraftRowCodec.headers(remote.extraHeaders).databaseValue),
            ("origin", origin.rawValue.databaseValue), ("review_state", review.rawValue.databaseValue),
            ("state", schedule.state.rawValue.databaseValue), ("send_at", schedule.sendAt.databaseValue),
            ("last_error", schedule.lastError.databaseValue),
            ("local_version", 1.databaseValue), ("synced_version", 1.databaseValue),
            ("agent_snapshot_json", (origin == .user ? nil : DraftRowCodec.content(remote.content)).databaseValue),
            ("gmail_seen_at", seenAt.databaseValue),
            ("created_at", now.databaseValue), ("updated_at", now.databaseValue),
        ] + Self.contentColumns(remote.content)
        try db.execute(sql: """
            INSERT INTO drafts (\(columns.map(\.0).joined(separator: ", ")))
            VALUES (\(Array(repeating: "?", count: columns.count).joined(separator: ", ")))
            """, arguments: StatementArguments(columns.map(\.1)))
        return tid
    }

    static func contentColumns(_ c: DraftContent) -> [(String, DatabaseValue)] {
        [
            ("from_email", c.from?.email.databaseValue ?? .null),
            ("to_json", DraftRowCodec.addresses(c.to).databaseValue),
            ("cc_json", DraftRowCodec.addresses(c.cc).databaseValue),
            ("bcc_json", DraftRowCodec.addresses(c.bcc).databaseValue),
            ("subject", c.subject.databaseValue),
            ("body_html", c.bodyHTML.databaseValue),
            ("body_text", c.bodyText.databaseValue),
            ("attachments_json", DraftRowCodec.attachments(c.attachments).databaseValue),
        ]
    }

    private static func messageLabelKeys(account: Int64, gmailMessageID: String, in db: Database) throws -> Set<String> {
        Labels.split(try String.fetchOne(db, sql: """
            SELECT label_ids FROM messages WHERE account_id = ? AND gmail_message_id = ?
            """, arguments: [account, gmailMessageID]) ?? "")
    }

    private static func draftCreationInFlight(account: Int64, in db: Database) throws -> Bool {
        for row in try Row.fetchAll(db, sql: """
            SELECT payload_json FROM pending_operations
            WHERE account_id = ? AND kind = 'upsert_draft' AND status = 'in_flight'
            """, arguments: [account]) {
            guard case let .upsertDraft(draftID, _) = try OperationPayloadCodec.decode(kind: .upsertDraft,
                                                                                      json: row["payload_json"]) else { continue }
            if try Int.fetchOne(db, sql: "SELECT 1 FROM drafts WHERE draft_uuid = ? AND gmail_draft_id IS NULL",
                                arguments: [draftID.rawValue]) != nil { return true }
        }
        return false
    }

    private static func deletedLocally(account: Int64, gmailMessageID: String, in db: Database) throws -> Bool {
        if try Int.fetchOne(db, sql: """
            SELECT 1 FROM drafts WHERE account_id = ? AND gmail_message_id = ? AND state = 'discarded' LIMIT 1
            """, arguments: [account, gmailMessageID]) != nil { return true }
        return try Int.fetchOne(db, sql: """
            SELECT 1 FROM deleted_messages WHERE account_id = ? AND gmail_message_id = ? AND history_id = ?
            """, arguments: [account, gmailMessageID, DraftMessages.tombstoneHistoryID]) != nil
    }

    // An upload of the draft that is running now or waiting to retry; either reads the row again before it uploads
    private static func upsertRunning(draft uuid: String, in db: Database) throws -> Bool {
        for row in try Row.fetchAll(db, sql: """
            SELECT payload_json FROM pending_operations
            WHERE kind = 'upsert_draft' AND (status = 'in_flight' OR (status = 'pending' AND attempts > 0))
            """) {
            if case let .upsertDraft(draftID, _) = try OperationPayloadCodec.decode(kind: .upsertDraft, json: row["payload_json"]),
               draftID.rawValue == uuid { return true }
        }
        return false
    }

    private static func upsertInFlight(draft uuid: String, in db: Database) throws -> Bool {
        for row in try Row.fetchAll(db, sql: """
            SELECT payload_json FROM pending_operations WHERE kind = 'upsert_draft' AND status = 'in_flight'
            """) {
            if case let .upsertDraft(draftID, _) = try OperationPayloadCodec.decode(kind: .upsertDraft, json: row["payload_json"]),
               draftID.rawValue == uuid { return true }
        }
        return false
    }
}
