import Foundation
import GRDB
import OpenHumanCore

enum SendMutations {
    static let maxUndoWindowMillis: Int64 = 86_400_000

    static func holdMillis(_ undoWindow: Duration) -> Int64 {
        min(max(0, MailStore.windowMillis(undoWindow)), maxUndoWindowMillis)
    }

    // `due`, for the scheduler: the send time it read and its own clock. The row is checked against both in the same
    // write, so a draft rescheduled, cancelled or discarded since that read is never sent on its old schedule
    static func send(_ id: DraftID, undoWindow: Duration, origin: OperationOrigin,
                     due: (sendAt: Int64, now: Int64)? = nil, in db: Database) throws -> SendReceipt {
        guard origin == .app || origin == .scheduler else {
            throw StoreError.conflict("only the app's send action or the send-later scheduler can send (origin \(origin.rawValue))")
        }
        let row = try DraftRow.load(id, in: db)
        try MailStore.requireWritableAccount(AccountID(row.account), in: db)
        switch row.state {
        case .sending: throw StoreError.conflict("draft \(id.rawValue) is already being sent")
        case .sent: throw StoreError.conflict("draft \(id.rawValue) was already sent")
        case .discarded: throw StoreError.conflict("draft \(id.rawValue) was discarded")
        case .editing, .scheduled, .failed: break
        }
        if try liveSendOp(for: row.uuid, in: db) != nil {
            throw StoreError.conflict("draft \(id.rawValue) already has a send queued")
        }
        if origin == .scheduler {
            guard row.state == .scheduled, !row.isDirty, row.gmailDraftID != nil else {
                throw StoreError.conflict("draft \(id.rawValue) is not a synced scheduled draft")
            }
            guard row.origin == .user || row.review == .approved else {
                throw StoreError.conflict("draft \(id.rawValue) needs review before it can send")
            }
            if let due {
                guard row.sendAt == due.sendAt else {
                    throw StoreError.conflict("draft \(id.rawValue) was rescheduled")
                }
                guard due.sendAt <= due.now else {
                    throw StoreError.conflict("draft \(id.rawValue) is not due yet")
                }
            }
        }
        let now = nowMillis()
        let sendAfter = now + holdMillis(undoWindow)
        var upsert: Int64?
        if row.isDirty || row.gmailDraftID == nil {
            upsert = try DraftMutations.enqueueUpsert(row, origin: origin, in: db)
        }
        // Why: saving or scheduling a draft already reported as gone clears its error but records the acknowledgement;
        // a send after that must still look for the copy that may have been sent elsewhere
        let goneBefore = (row.state == .failed && MailStore.isGmailDraftGoneError(row.lastError)) || row.goneAcknowledged
        var prior = try earlierSends(of: row, recreate: goneBefore, in: db)
        // Why: the user was told a copy may already have been sent from another client, in answer to their own Send,
        // and sent it again anyway. A hold an upload made (`heldAsSentElsewhereError`) confirms nothing: the user may
        // not have seen it, so this send looks again
        prior.sentElsewhereConfirmed = row.state == .failed && row.lastError == MailStore.mayHaveBeenSentElsewhereError
        // Why: a Gmail copy of this draft was gone and the draft was created again since. However the send was started
        // (an autosave that recreated it quietly, an edit after a warning, a schedule), it looks in the gone copies'
        // threads until one is sent, unless the user just confirmed after the warning
        if let check = row.goneCheck { prior.lookForSentElsewhere(check) }
        let send = try OpWriter.insert(account: row.account, payload: .sendDraft(draftID: id), origin: origin,
                                       coalesceKey: nil, dependsOn: upsert, notBefore: sendAfter, in: db)
        try MailStore.storeSendProgress(prior, op: send, in: db)
        let review = origin == .app && row.review == .pending ? DraftReviewState.approved : row.review
        try db.execute(sql: """
            UPDATE drafts SET state = 'sending', last_error = NULL, review_state = ?, updated_at = ? WHERE draft_uuid = ?
            """, arguments: [review.rawValue, now, row.uuid])
        if let tid = row.tid { try ThreadAggregator.refresh(tids: [tid], in: db) }
        return SendReceipt(draftID: id, upsertOperationID: upsert.map { OperationID(rawValue: $0) },
                           sendOperationID: OperationID(rawValue: send), sendAfter: MailStore.storeDate(millis: sendAfter))
    }

    // Cancelling a send also drops any schedule the draft had, whoever started the send (the scheduler, or the app's
    // Send on a scheduled draft). Left on the row, an Undo or the launch reconcile of an interrupted send would derive
    // the draft back to `scheduled`, perhaps past due, and the scheduler would send what the person had just stopped.
    // The send itself leaves the schedule alone, so its own checks for a Gmail draft gone or changed elsewhere still run
    static func cancelSend(_ receipt: SendReceipt, in db: Database) throws -> Bool {
        let op = try Row.fetchOne(db, sql: "SELECT claimed_at, not_before FROM pending_operations WHERE op_id = ?",
                                  arguments: [receipt.sendOperationID.rawValue])
        let interrupted = (op?["claimed_at"] as Int64?) == nil && (op?["not_before"] as Int64? ?? .max) < nowMillis() - 3_600_000
        try db.execute(sql: """
            UPDATE pending_operations SET status = 'cancelled', claimed_by = NULL, updated_at = ?
            WHERE op_id = ? AND kind = 'send_draft' AND status = 'pending' AND attempts = 0
            """, arguments: [nowMillis(), receipt.sendOperationID.rawValue])
        guard db.changesCount == 1 else { return false }
        let row = try DraftRow.load(receipt.draftID, in: db)
        guard row.state == .sending else { return true }
        let error: DatabaseValue = interrupted ? "send was interrupted".databaseValue : .null
        if row.sendAt != nil || DraftRowCodec.header(OHGmailLabels.sendAtHeader, in: row.headers) != nil {
            let sets = DraftMutations.unschedule(row).filter { $0.0 != "last_error" } + [("last_error", error)]
            _ = try DraftMutations.bump(row, sets: sets, in: db)
            _ = try DraftMutations.enqueueUpsert(try DraftRow.load(receipt.draftID, in: db), origin: .app, in: db)
        } else {
            try db.execute(sql: "UPDATE drafts SET state = 'editing', last_error = ?, updated_at = ? WHERE draft_uuid = ?",
                           arguments: [error, nowMillis(), row.uuid])
            if let tid = row.tid { try ThreadAggregator.refresh(tids: [tid], in: db) }
        }
        return true
    }

    static func sendNow(_ receipt: SendReceipt, in db: Database) throws -> Bool {
        try db.execute(sql: """
            UPDATE pending_operations SET not_before = MIN(not_before, ?), updated_at = ?
            WHERE op_id = ? AND kind = 'send_draft' AND status = 'pending'
            """, arguments: [nowMillis(), nowMillis(), receipt.sendOperationID.rawValue])
        return db.changesCount == 1
    }

    // The floored minute must be after now, or the draft would be sent at once with no undo window
    static func schedule(_ id: DraftID, at: Date, onlyIfNoReply: Bool = false, now: Int64 = nowMillis(),
                         in db: Database) throws {
        let row = try DraftRow.load(id, in: db)
        try MailStore.requireWritableAccount(AccountID(row.account), in: db)
        try DraftMutations.requireEditable(row)
        guard row.origin == .user || row.review == .approved else {
            throw StoreError.conflict("draft \(id.rawValue) needs review before it can be scheduled")
        }
        if onlyIfNoReply, row.tid == nil { throw StoreError.conflict("only a reply can wait for no reply") }
        let label = ScheduleLabel(kind: .scheduled, due: at)
        let stamp = ScheduleStamp.format(label.due)
        let due = MailStore.storeMillis(label.due)
        guard due > now else { throw StoreError.conflict("the scheduled time has passed") }
        try ScheduledSendHolds.clearMark(draft: row.uuid, account: row.account, in: db)
        let condition = DraftRowCodec.header(OHGmailLabels.sendAtConditionHeader, in: row.headers)
        let hasCondition = condition != nil
        if row.state == .scheduled, row.sendAt == due,
           DraftRowCodec.header(OHGmailLabels.sendAtHeader, in: row.headers) == stamp, hasCondition == onlyIfNoReply { return }
        if try LabelIndex.load(account: row.account, in: db).keyByName[label.name] == nil {
            try SnoozeMutations.checkBudget(account: row.account, in: db)
        }
        var headers = DraftMutations.withoutSendAt(row.headers)
        headers[OHGmailLabels.sendAtHeader] = stamp
        if onlyIfNoReply, row.state == .scheduled, let condition {
            headers[OHGmailLabels.sendAtConditionHeader] = condition
        } else if onlyIfNoReply, let tid = row.tid {
            let newest = try String.fetchOne(db, sql: """
                SELECT gmail_message_id FROM messages WHERE tid = ? AND is_draft = 0 AND in_trash = 0 AND in_spam = 0
                ORDER BY internal_date DESC, mid DESC LIMIT 1
                """, arguments: [tid])
            headers[OHGmailLabels.sendAtConditionHeader] = SendAtCondition(anchor: newest.map { GmailMessageID($0) }).headerValue
        }
        _ = try DraftMutations.bump(row, sets: [
            ("state", DraftState.scheduled.rawValue.databaseValue), ("send_at", due.databaseValue),
            ("last_error", DatabaseValue.null), ("extra_headers_json", DraftRowCodec.headers(headers).databaseValue),
        ], in: db)
        _ = try DraftMutations.enqueueUpsert(try DraftRow.load(id, in: db), origin: .app, in: db)
    }

    static func cancelSchedule(_ id: DraftID, in db: Database) throws {
        let row = try DraftRow.load(id, in: db)
        let hasHeader = DraftRowCodec.header(OHGmailLabels.sendAtHeader, in: row.headers) != nil
        guard row.state == .scheduled || (row.state == .failed && (hasHeader || row.sendAt != nil)) else { return }
        try ScheduledSendHolds.clearMark(draft: row.uuid, account: row.account, in: db)
        _ = try DraftMutations.bump(row, sets: DraftMutations.unschedule(row), in: db)
        _ = try DraftMutations.enqueueUpsert(try DraftRow.load(id, in: db), origin: .app, in: db)
    }

    // Why: an earlier send of this draft may still turn up in Gmail, also after the user edited the draft and sent
    // again: after the Gmail draft was gone, after a send Gmail never confirmed, or after one it confirmed that was not
    // recorded here. The new send looks for every earlier send's copy before sending, and knows which versions may
    // already have gone out. After a gone Gmail draft it may also create the Gmail draft again.
    static func earlierSends(of row: DraftRow, recreate: Bool, in db: Database) throws -> SendProgress {
        var progress = SendProgress(recreateGoneDraft: recreate, contentDigest: MailStore.contentDigest(row.content))
        var hasEarlier = false
        for r in try Row.fetchAll(db, sql: """
            SELECT op_id, payload_json FROM pending_operations
            WHERE kind = 'send_draft' AND instr(payload_json, ?) > 0 ORDER BY op_id DESC
            """, arguments: [row.uuid]) {
            guard case let .sendDraft(draft) = try OperationPayloadCodec.decode(kind: .sendDraft, json: r["payload_json"]),
                  draft.rawValue == row.uuid else { continue }
            hasEarlier = true
            let earlier = try MailStore.sendProgress(r["op_id"], in: db)
            progress.priorMessageIDs += earlier.priorMessageIDs
            progress.priorGmailMessageIDs += earlier.priorGmailMessageIDs + earlier.wroteMessageIDs
            progress.priorSentDigests += earlier.priorSentDigests
            if earlier.mayHaveSent { progress.priorSentDigests.append(earlier.contentDigest ?? "") }
            if progress.priorSentMessageID == nil {
                progress.priorSentMessageID = earlier.sentMessageID ?? earlier.priorSentMessageID
            }
            progress.noteDraftSeen(at: earlier.draftSeenAt)
        }
        // Why: Gmail dates a draft's message when it was saved, and an upload or drafts sync records when it saw the
        // draft, so the draft existed then; a copy of it sent from another client is dated later. The recorded time
        // stays when sync removes the message row of a draft that is gone
        progress.noteDraftSeen(at: MailStore.seenByLocalClock(row.gmailSeenAt).map { MailStore.storeDate(millis: $0) })
        if let message = row.gmailMessageID, let saved = try Int64.fetchOne(db, sql: """
            SELECT internal_date FROM messages WHERE account_id = ? AND gmail_message_id = ?
            """, arguments: [row.account, message]) {
            progress.noteDraftSeen(at: MailStore.storeDate(millis: saved))
        }
        // The draft's message as it is now may be the one an earlier send left; its row may be gone by the next look
        if hasEarlier || recreate, let message = row.gmailMessageID {
            progress.priorGmailMessageIDs.insert(message, at: 0)
            if let rfc822 = try String.fetchOne(db, sql: """
                SELECT rfc822_message_id FROM messages WHERE account_id = ? AND gmail_message_id = ?
                """, arguments: [row.account, message]) {
                progress.priorMessageIDs.insert(rfc822, at: 0)
            }
        }
        progress.priorMessageIDs = unique(progress.priorMessageIDs)
        progress.priorGmailMessageIDs = unique(progress.priorGmailMessageIDs)
        progress.priorSentDigests = Array(Set(progress.priorSentDigests)).sorted()
        return progress
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func liveSendOp(for uuid: String, in db: Database) throws -> Int64? {
        for r in try Row.fetchAll(db, sql: """
            SELECT op_id, payload_json FROM pending_operations
            WHERE kind = 'send_draft' AND status IN ('pending', 'in_flight') ORDER BY op_id
            """) {
            if case let .sendDraft(draft) = try OperationPayloadCodec.decode(kind: .sendDraft, json: r["payload_json"]),
               draft.rawValue == uuid { return r["op_id"] }
        }
        return nil
    }
}

extension MailStore {
    // The error a send is failed with when the Gmail draft was changed elsewhere after it was queued
    public static let remoteChangedSendError = "Changed in Gmail after it was queued to send. Check it, then send again."
    // The error a send is failed with when its Gmail draft was gone and no sent copy was found
    public static let gmailDraftGoneSendError =
        "The Gmail draft is gone and may have been sent elsewhere. Check Sent before sending it again."
    // Earlier builds failed a send whose Gmail draft was gone with this error
    static let legacyGmailDraftGoneSendError = "the Gmail draft was deleted or sent elsewhere"
    // The error a send is failed with when none of its tries was confirmed and no sent copy turned up for a day
    public static let unconfirmedSendError =
        "Gmail did not confirm this send and no sent copy was found. Check Sent before sending it again."
    // The error a send is failed with when Gmail took the draft after a send, but no sent copy turned up
    public static let sentCopyMissingSendError =
        "Gmail took this draft for sending, but no sent copy turned up, so it may not have been sent. Check Sent before sending it again."
    // The error a send that never issued a drafts.send is failed with when an earlier version of the draft was
    // already sent; the edits stay here
    public static let earlierVersionSentError =
        "An earlier version of this message was already sent, and your changes were not. They are kept here. Check Sent before sending them."
    // The same, after this send issued a drafts.send of its own: its copy may be the one found, so the user is not
    // told the changes were not sent
    public static let thisOrEarlierVersionSentError =
        "This message or an earlier version of it may already have been sent. Check Sent before doing anything else."

    // The error a send (or an upload that would create the draft in Gmail again) is failed with when a message with the
    // draft's subject and recipients was sent in its thread after the draft was last seen: Gmail's own clients send a
    // draft under new ids, so this may be it. Also when a gone draft's thread was never known. Sending right after this
    // error sends it; after an edit, a schedule or a cancelled send, the next send asks again. Only a send's check
    // leaves this error: it answers the user's own Send press.
    public static let mayHaveBeenSentElsewhereError =
        "This message may already have been sent from Gmail or another app. Check Sent. To send it anyway, send it again."

    // The error an upload (an autosave or a save) holds a draft with when it finds such a copy. The user may never
    // have seen it: the compose window can still be open when it arrives. So it confirms nothing, and the next Send
    // looks again and, on a match, fails with `mayHaveBeenSentElsewhereError`
    public static let heldAsSentElsewhereError =
        "This message may already have been sent from Gmail or another app. Check Sent before sending it."

    // The Gmail draft is gone after a send: "Send again" looks for a sent copy once more, then creates it again
    public static func isGmailDraftGoneError(_ error: String?) -> Bool {
        error == gmailDraftGoneSendError || error == legacyGmailDraftGoneSendError || error == sentCopyMissingSendError
            || error == mayHaveBeenSentElsewhereError || error == heldAsSentElsewhereError
    }

    // A failed send whose text may be the only copy left: the drafts sweep keeps it even when its Gmail draft is gone
    public static func isKeptAfterFailedSendError(_ error: String?) -> Bool {
        isGmailDraftGoneError(error) || error == unconfirmedSendError || error == earlierVersionSentError
            || error == thisOrEarlierVersionSentError
    }

    public func send(_ id: DraftID, undoWindow: Duration, origin: OperationOrigin) throws -> SendReceipt {
        try write { db in try SendMutations.send(id, undoWindow: undoWindow, origin: origin, in: db) }
    }

    /// The send-later scheduler's send of a draft it found due at `sendAt`. Refused with a conflict unless the draft is
    /// still a synced scheduled draft due at exactly that time, and that time is not after `now`, and also when its
    /// conversation is in Trash or Spam or a hold still marks it.
    public func sendScheduled(_ id: DraftID, dueAt sendAt: Date, now: Date) throws -> SendReceipt {
        try write { db in
            if try ScheduledSendHolds.refusesScheduledSend(id, in: db) {
                throw StoreError.conflict("its conversation is in Trash or Spam, or was deleted")
            }
            return try SendMutations.send(id, undoWindow: .zero, origin: .scheduler,
                                          due: (sendAt: Self.storeMillis(sendAt), now: Self.storeMillis(now)), in: db)
        }
    }

    public func cancelSend(_ receipt: SendReceipt) throws -> Bool {
        try write { db in try SendMutations.cancelSend(receipt, in: db) }
    }

    public func sendNow(_ receipt: SendReceipt) throws -> Bool {
        try write { db in try SendMutations.sendNow(receipt, in: db) }
    }

    public func scheduleSend(_ id: DraftID, at: Date) throws {
        try write { db in try SendMutations.schedule(id, at: at, in: db) }
    }

    public func scheduleSend(_ id: DraftID, at: Date, onlyIfNoReply: Bool) throws {
        try write { db in try SendMutations.schedule(id, at: at, onlyIfNoReply: onlyIfNoReply, in: db) }
    }

    public func scheduledSendHasReply(_ draft: DraftListItem) throws -> Bool? {
        guard let value = DraftRowCodec.header(OHGmailLabels.sendAtConditionHeader, in: draft.extraHeaders) else { return false }
        guard let condition = SendAtCondition(headerValue: value) else { return nil }
        // Why: a reply to a known message cannot be ruled out without the draft's conversation, so the send waits
        guard let thread = draft.thread else { return condition.anchor == nil ? false : nil }
        return try read { db in
            try Self.hasReply(tid: thread.rowID.rawValue, account: thread.accountID.rawValue,
                              anchor: condition.anchor?.rawValue, in: db)
        }
    }

    public func cancelScheduledSend(_ id: DraftID) throws {
        try write { db in try SendMutations.cancelSchedule(id, in: db) }
    }

    // A send rewrote the Gmail draft: later checks compare Gmail's copy with this message, not the replaced one
    public func recordSendRewrite(_ id: DraftID, gmailDraftID: GmailDraftID, gmailMessageID: GmailMessageID) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE drafts SET gmail_message_id = ?, updated_at = ?
                WHERE draft_uuid = ? AND gmail_draft_id = ? AND state = 'sending'
                """, arguments: [gmailMessageID.rawValue, nowMillis(), id.rawValue, gmailDraftID.rawValue])
        }
    }

    // A send whose Gmail draft was gone created it again from the text kept here
    public func attachRecreatedGmailDraft(_ id: DraftID, replacing old: GmailDraftID, gmailDraftID: GmailDraftID,
                                          gmailMessageID: GmailMessageID, gmailThreadID: GmailThreadID?,
                                          requestedAt: Date? = nil) throws {
        try write { db in
            let before = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue])
                .map { DraftRow($0) }
            try db.execute(sql: """
                UPDATE drafts SET gmail_draft_id = ?, gmail_message_id = ?, gmail_thread_id = COALESCE(?, gmail_thread_id),
                    gmail_seen_at = ?, updated_at = ?
                WHERE draft_uuid = ? AND gmail_draft_id = ? AND state = 'sending'
                """, arguments: [gmailDraftID.rawValue, gmailMessageID.rawValue, gmailThreadID?.rawValue,
                                 min(requestedAt.map { Self.storeMillis($0) } ?? nowMillis(), nowMillis()),
                                 nowMillis(), id.rawValue, old.rawValue])
            guard db.changesCount == 1, let before else {
                throw StoreError.conflict("draft \(id.rawValue) is no longer sending from Gmail draft \(old.rawValue)")
            }
            // Why: the send looked in the gone copy's thread just now; a later send of this draft, if this one does not
            // go out, still looks there and not only in the thread Gmail gave the new copy
            try GoneDrafts.markGone(before, looked: true, in: db)
        }
    }
}
