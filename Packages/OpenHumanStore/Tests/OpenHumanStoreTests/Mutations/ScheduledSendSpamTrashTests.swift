import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

// A scheduled reply must not go out from a conversation the user sent to Trash or Spam, and moving it back restores
// the schedule it had, unless its time passed meanwhile
@Suite struct ScheduledSendSpamTrashTests {
    private struct Snapshot: Equatable {
        var state: String
        var sendAt: Int64?
        var lastError: String?
        var headers: String?
        var localVersion: Int
    }

    private func snapshot(_ f: MutationFixture, _ id: DraftID) throws -> Snapshot {
        let row = try f.draftRow(id)
        return Snapshot(state: row["state"], sendAt: row["send_at"], lastError: row["last_error"],
                        headers: row["extra_headers_json"], localVersion: row["local_version"])
    }

    // Three conversations, with a reply in the second one scheduled for tomorrow and synced
    private func scheduledReply(_ f: MutationFixture) throws -> (refs: [ThreadRef], draft: DraftID) {
        let refs = try f.seed(3)
        let id = try f.syncedDraft(replyTo: "m2")
        try f.store.scheduleSend(id, at: Date().addingTimeInterval(86_400))
        try f.drain()
        let draft = try #require(try f.store.draft(id))
        #expect(draft.thread?.rowID == refs[1].rowID)
        #expect(draft.state == .scheduled && !draft.isDirty)
        return (refs, id)
    }

    private func isDue(_ f: MutationFixture, _ id: DraftID) throws -> Bool {
        let due = try f.store.dueItems(account: f.account, now: Date().addingTimeInterval(30 * 86_400))
        return due.scheduledSendsDue.contains { $0.id == id }
    }

    private func pendingUploads(_ f: MutationFixture) throws -> Int {
        try f.ops([.pending]).filter { if case .upsertDraft = $0.payload { return true } else { return false } }.count
    }

    // Why: the store reads the wall clock, so the time passing is simulated by moving the send time into the past. A
    // hold's mark records the send time it was made for, and a different time means the user rescheduled, which drops
    // the hold. So the mark moves with it, as though the earlier time had been the schedule all along
    private func pastSendTime(_ f: MutationFixture, _ id: DraftID) throws {
        let past = epochMillis(Date().addingTimeInterval(-60))
        try f.store.write { db in
            let previous = try Int64.fetchOne(db, sql: "SELECT send_at FROM drafts WHERE draft_uuid = ?",
                                              arguments: [id.rawValue])
            try db.execute(sql: "UPDATE drafts SET send_at = ? WHERE draft_uuid = ?", arguments: [past, id.rawValue])
            var marks = try ScheduledSendHolds.marks(account: f.account.rawValue, in: db)
            guard var mark = marks[id.rawValue], mark.sendAt == previous else { return }
            mark.sendAt = past
            marks[id.rawValue] = mark
            let json = String(decoding: try JSONEncoder().encode(marks), as: UTF8.self)
            try db.execute(sql: "UPDATE settings SET value_json = ? WHERE key = ?",
                           arguments: [json, ScheduledSendHolds.marksKey])
        }
    }

    private func move(_ f: MutationFixture, _ refs: [ThreadRef], spam: Bool) throws -> ActionReceipt {
        try f.store.apply(spam ? .markSpam(refs) : .trash(refs), origin: .app)
    }

    @Test(arguments: [false, true], [false, true])
    func aBulkMoveHoldsTheScheduledReplyAndUndoRestoresItsSchedule(spam: Bool, drained: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        let uploadsBefore = try pendingUploads(f)

        let receipt = try move(f, refs, spam: spam)
        let held = try snapshot(f, id)
        #expect(held.state == DraftState.failed.rawValue)
        #expect(held.lastError == (spam ? ScheduledSendHold.spamReason : ScheduledSendHold.trashReason))
        #expect(held.sendAt == before.sendAt && held.headers == before.headers && held.localVersion == before.localVersion,
                "the draft and its schedule are kept as they were")
        #expect(try pendingUploads(f) == uploadsBefore, "nothing is uploaded for the hold")
        let due = try isDue(f, id)
        #expect(!due)
        #expect(try f.store.nextDueTime(account: f.account, kinds: [.sendLater]) == nil)

        if drained {
            try f.drain()
            #expect(try snapshot(f, id) == held, "the drained move keeps the hold")
        }
        _ = try #require(try f.store.undo(receipt, origin: .app))
        #expect(try snapshot(f, id) == before, "undo restores exactly the earlier schedule")
        let dueAgain = try isDue(f, id)
        #expect(dueAgain)
    }

    // Gmail refusing the trash brings the conversation back, which releases the reply it held: when the whole op
    // fails, and when only that conversation's message fails after the others were trashed
    @Test(arguments: [false, true])
    func aTrashGmailRefusesReleasesTheHeldReply(partly: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        let receipt = try move(f, refs, spam: false)
        #expect(try snapshot(f, id).state == DraftState.failed.rawValue)
        let op = try #require(receipt.operationIDs.first)
        if partly {
            let item = try #require(try f.store.operation(op))
            let targets = try #require(MailStore.targetIDs(of: item.payload))
            try f.store.recordProgress(op, done: targets.filter { $0.rawValue != "m2" })
        }

        let failed = try f.store.failOperation(op, code: "bad_request", message: "refused")
        #expect((failed != op) == partly)
        #expect(try snapshot(f, id) == before, "the reply is scheduled again as it was")
    }

    // The queue's own cancel paths leave the conversation where it was, so they release the reply as Undo does
    @Test(arguments: [false, true], ["stale_schedule", "superseded", "target_gone"])
    func aMoveTheQueueCancelsReleasesTheHeldReply(spam: Bool, code: String) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        let receipt = try move(f, refs, spam: spam)
        #expect(try snapshot(f, id).state == DraftState.failed.rawValue)
        let op = try #require(receipt.operationIDs.first)

        let ended = try f.store.failOperation(op, code: code, message: "cancelled")
        #expect(ended == op)
        let cancelled = try f.op(op)
        #expect(cancelled.status == .cancelled && cancelled.lastErrorCode == code)
        #expect(try snapshot(f, id) == before, "the reply is scheduled again as it was")
        let due = try isDue(f, id)
        #expect(due)
    }

    // A move the queue drops because its messages are gone from Gmail leaves nothing to move back, so the reply stays
    // held, as when the conversation is deleted
    @Test(arguments: [false, true])
    func aMoveCancelledBecauseItsMessagesAreGoneKeepsTheReplyHeld(spam: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        let op = try #require(try move(f, [refs[1]], spam: spam).operationIDs.first)
        _ = try f.store.deleteMessages([GmailMessageID("m2")], account: f.account, historyID: HistoryID(50))
        if try f.op(op).status == .pending {
            _ = try f.store.failOperation(op, code: "target_gone", message: "cancelled")
        }

        let cancelled = try f.op(op)
        #expect(cancelled.status == .cancelled && cancelled.lastErrorCode == "target_gone")
        let row = try snapshot(f, id)
        #expect(row.state == DraftState.failed.rawValue)
        #expect(row.lastError == (spam ? ScheduledSendHold.spamReason : ScheduledSendHold.trashReason),
                "the hold keeps the reason it was made for")
        #expect(row.sendAt == before.sendAt)
        let due = try isDue(f, id)
        #expect(!due)
    }

    // Retry runs the refused trash again, which holds the reply again; undoing the retry releases it
    @Test func retryingARefusedTrashHoldsTheReplyAgain() throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        let op = try #require(try move(f, refs, spam: false).operationIDs.first)
        try f.claim()
        let failed = try f.store.failOperation(op, code: "bad_request", message: "refused")
        #expect(try snapshot(f, id) == before)

        let retry = try f.store.retryFailedOperation(failed, origin: .app)
        let held = try snapshot(f, id)
        #expect(held.state == DraftState.failed.rawValue && held.lastError == ScheduledSendHold.trashReason)
        _ = try #require(try f.store.undo(retry, origin: .app))
        #expect(try snapshot(f, id) == before)
    }

    @Test(arguments: [false, true])
    func aConversationLeftOutOfTheSelectionKeepsItsSchedule(spam: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        _ = try move(f, [refs[0], refs[2]], spam: spam)
        #expect(try snapshot(f, id) == before)
    }

    @Test(arguments: [false, true], [false, true])
    func undoAfterTheTimePassedLeavesTheReplyHeldWithAReason(spam: Bool, drained: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let receipt = try move(f, refs, spam: spam)
        if drained { try f.drain() }
        try pastSendTime(f, id)

        _ = try #require(try f.store.undo(receipt, origin: .app))
        let row = try #require(try f.store.draft(id))
        #expect(row.state == .failed)
        #expect(row.lastError == ScheduledSendHold.passedReason)
        #expect(row.sendAt != nil, "the time stays, so the user sees what was missed")
        let due = try isDue(f, id)
        #expect(!due, "nothing goes out late")
    }

    @Test(arguments: [false, true])
    func untrashOrNotSpamLaterReArmsOnlyAScheduleStillAhead(passed: Bool) throws {
        for spam in [false, true] {
            let f = try MutationFixture()
            let (refs, id) = try scheduledReply(f)
            let before = try snapshot(f, id)
            _ = try move(f, refs, spam: spam)
            try f.drain()
            if passed { try pastSendTime(f, id) }

            _ = try f.store.apply(spam ? .markNotSpam([refs[1]]) : .untrash([refs[1]]), origin: .app)
            let row = try #require(try f.store.draft(id))
            if passed {
                #expect(row.state == .failed && row.lastError == ScheduledSendHold.passedReason)
                let due = try isDue(f, id)
                #expect(!due)
            } else {
                #expect(try snapshot(f, id) == before)
            }
        }
    }

    @Test func aDraftForANewMessageIsNeverHeld() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: Date().addingTimeInterval(86_400))
        try f.drain()
        let before = try snapshot(f, id)
        _ = try f.store.apply(.trash(refs), origin: .app)
        #expect(try snapshot(f, id) == before)
        let held = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        #expect(held.isEmpty)
    }

    // A move made on another device or in Gmail arrives through sync, which does not hold the draft itself
    @Test(arguments: [false, true])
    func aMoveSeenThroughSyncIsHeldByTheRunnerPassAndRefusedAtSendTime(spam: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let flag = spam ? "in_spam" : "in_trash"
        try f.store.write { db in
            try db.execute(sql: "UPDATE messages SET \(flag) = 1 WHERE tid = ? AND is_draft = 0",
                           arguments: [refs[1].rowID.rawValue])
        }
        let sendAt = try #require(try f.store.draft(id)?.sendAt)
        #expect(throws: StoreError.self) {
            _ = try f.store.sendScheduled(id, dueAt: sendAt, now: sendAt.addingTimeInterval(1))
        }
        let refused = try f.store.draft(id)
        #expect(refused?.state == .scheduled, "the refused send left the draft as it was")

        let held = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        #expect(held == [id])
        let heldRow = try f.store.draft(id)
        #expect(heldRow?.lastError == (spam ? ScheduledSendHold.spamReason : ScheduledSendHold.trashReason))
        let again = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        #expect(again.isEmpty, "a draft is reported once when it is held")

        try f.store.write { db in
            try db.execute(sql: "UPDATE messages SET \(flag) = 0 WHERE tid = ? AND is_draft = 0",
                           arguments: [refs[1].rowID.rawValue])
        }
        _ = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        let released = try f.store.draft(id)
        #expect(released?.state == .scheduled && released?.sendAt == sendAt,
                "moved back in Gmail before its time, the schedule is released")
    }

    // Emptying Spam or Trash, Delete forever or Gmail's purge removes the conversation's mail. The draft is left, and
    // with nothing to move back it stays held, also when a change from Gmail derives it back to scheduled
    @Test func deletingTheConversationKeepsTheReplyHeld() throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        _ = try move(f, refs, spam: true)
        try f.drain()
        _ = try f.store.deleteMessages([GmailMessageID("m2")], account: f.account, historyID: HistoryID(50))

        let held = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        #expect(held.isEmpty, "the draft was already held")
        let row = try snapshot(f, id)
        #expect(row.state == DraftState.failed.rawValue)
        #expect(row.lastError == ScheduledSendHold.deletedReason)
        #expect(row.sendAt == before.sendAt)
        let due = try isDue(f, id)
        #expect(!due)

        try f.store.write { db in
            try db.execute(sql: "UPDATE drafts SET state = 'scheduled', last_error = NULL WHERE draft_uuid = ?",
                           arguments: [id.rawValue])
        }
        let sendAt = try #require(try f.store.draft(id)?.sendAt)
        #expect(throws: StoreError.self) {
            _ = try f.store.sendScheduled(id, dueAt: sendAt, now: sendAt.addingTimeInterval(1))
        }
        let again = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        #expect(again.isEmpty, "held again without a second notice")
        let reheld = try f.store.draft(id)
        #expect(reheld?.state == .failed && reheld?.lastError == ScheduledSendHold.deletedReason)
    }

    // Gmail files the other side's next message in the Inbox while the rest of the conversation stays in Trash. That
    // is not the user moving it back, so the reply stays held until Untrash
    @Test(arguments: [false, true])
    func aNewIncomingMessageDoesNotReleaseTheHold(spam: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let before = try snapshot(f, id)
        _ = try move(f, refs, spam: spam)
        try f.drain()
        let held = try snapshot(f, id)
        try f.upsert([.fixture("m2-next", thread: "t2", minutes: 20, labels: ["INBOX", "UNREAD"])])

        _ = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        let stillHeld = try snapshot(f, id)
        #expect(stillHeld == held)
        let due = try isDue(f, id)
        #expect(!due)

        _ = try f.store.apply(spam ? .markNotSpam([refs[1]]) : .untrash([refs[1]]), origin: .app)
        let released = try snapshot(f, id)
        #expect(released == before, "moving it back releases the schedule")
    }

    // The scheduler queued the send, and the queue has not started it when the user moves the conversation
    @Test(arguments: [false, true])
    func aMoveStopsASendTheSchedulerQueuedButTheQueueHasNotStarted(spam: Bool) throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        try pastSendTime(f, id)
        let sendAt = try #require(try f.store.draft(id)?.sendAt)
        let receipt = try f.store.sendScheduled(id, dueAt: sendAt, now: Date())
        let queued = try f.store.draft(id)
        #expect(queued?.state == .sending)

        _ = try move(f, refs, spam: spam)
        let op = try f.op(receipt.sendOperationID)
        #expect(op.status == .cancelled)
        let row = try #require(try f.store.draft(id))
        #expect(row.state == .failed)
        #expect(row.lastError == (spam ? ScheduledSendHold.spamReason : ScheduledSendHold.trashReason))
        let done = try f.drain()
        let sent = done.filter { if case .sendDraft = $0.payload { return true } else { return false } }
        #expect(sent.isEmpty)
    }

    @Test func aSendTheQueueStartedIsLeftAlone() throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        try pastSendTime(f, id)
        let sendAt = try #require(try f.store.draft(id)?.sendAt)
        let receipt = try f.store.sendScheduled(id, dueAt: sendAt, now: Date())
        try f.store.write { db in
            try db.execute(sql: "UPDATE pending_operations SET attempts = 1 WHERE op_id = ?",
                           arguments: [receipt.sendOperationID.rawValue])
        }
        _ = try move(f, refs, spam: false)
        let op = try f.op(receipt.sendOperationID)
        #expect(op.status == .pending)
        let row = try f.store.draft(id)
        #expect(row?.state == .sending)
    }

    @Test func savingAHeldDraftKeepsItsScheduleAndSavingAnotherFailedDraftDropsIt() throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        _ = try move(f, refs, spam: false)
        let held = try snapshot(f, id)
        _ = try f.store.updateDraft(id, content: MutationFixture.content("Changed"), expectedVersion: nil)
        let saved = try snapshot(f, id)
        #expect(saved.state == DraftState.failed.rawValue && saved.lastError == ScheduledSendHold.trashReason)
        #expect(saved.sendAt == held.sendAt && saved.headers == held.headers)
        #expect(saved.localVersion == held.localVersion + 1)

        try f.store.write { db in
            try db.execute(sql: "UPDATE drafts SET last_error = 'missed' WHERE draft_uuid = ?", arguments: [id.rawValue])
        }
        _ = try f.store.updateDraft(id, content: MutationFixture.content("Again"), expectedVersion: nil)
        let plain = try snapshot(f, id)
        #expect(plain.state == DraftState.editing.rawValue)
        #expect(plain.sendAt == nil && plain.lastError == nil)
    }

    // Cancelling a held reply and scheduling it again for the same time is the user's new choice; the old hold must
    // not take it back, neither when the other side's next message makes the conversation visible nor after Untrash
    @Test func cancellingAndReschedulingAHeldReplyDropsItsHold() throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        let sendAt = try #require(try f.store.draft(id)?.sendAt)
        _ = try move(f, refs, spam: false)
        try f.drain()
        let held = try f.store.draft(id)
        #expect(held?.state == .failed)

        try f.store.cancelScheduledSend(id)
        try f.store.scheduleSend(id, at: sendAt)
        let marks = try f.store.read { db in try ScheduledSendHolds.marks(account: f.account.rawValue, in: db) }
        #expect(marks[id.rawValue] == nil, "the new schedule starts with no hold")

        try f.upsert([.fixture("m2-next", thread: "t2", minutes: 20, labels: ["INBOX", "UNREAD"])])
        let newlyHeld = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        #expect(newlyHeld.isEmpty)
        let afterPass = try f.store.draft(id)
        #expect(afterPass?.state == .scheduled && afterPass?.sendAt == sendAt, "the visible conversation does not hold it")

        _ = try f.store.apply(.untrash([refs[1]]), origin: .app)
        let movedBack = try f.store.draft(id)
        #expect(movedBack?.state == .scheduled && movedBack?.sendAt == sendAt && movedBack?.lastError == nil,
                "moving the conversation back does not hold it again")
    }

    // SQLite gives a new row the id of the newest row deleted before it, so a new message can have an id at or below
    // the hold's. Its date is after the hold, so it does not count as the conversation moved back
    @Test func aNewMessageWithAReusedIdDoesNotReleaseTheHold() throws {
        let f = try MutationFixture()
        let (refs, id) = try scheduledReply(f)
        _ = try move(f, refs, spam: false)
        try f.drain()
        let held = try snapshot(f, id)
        try f.upsert([.fixture("m2-next", thread: "t2", minutes: 20, labels: ["INBOX", "UNREAD"])])
        let newMid = try f.store.read { db in
            try Int64.fetchOne(db, sql: "SELECT mid FROM messages WHERE gmail_message_id = 'm2-next'")
        }
        let reused = try #require(newMid)
        let stored = try f.store.read { db in try ScheduledSendHolds.marks(account: f.account.rawValue, in: db) }
        var mark = try #require(stored[id.rawValue])
        #expect(mark.at != nil, "the hold records when it was made")
        mark.mid = reused
        var marks = stored
        marks[id.rawValue] = mark
        let json = String(decoding: try JSONEncoder().encode(marks), as: UTF8.self)
        let later = epochMillis(Date().addingTimeInterval(3_600))
        try f.store.write { db in
            try db.execute(sql: "UPDATE messages SET internal_date = ? WHERE gmail_message_id = 'm2-next'",
                           arguments: [later])
            try db.execute(sql: "UPDATE settings SET value_json = ? WHERE key = ?",
                           arguments: [json, ScheduledSendHolds.marksKey])
        }

        _ = try f.store.updateScheduledSendHolds(account: f.account, now: Date())
        let after = try snapshot(f, id)
        #expect(after == held, "the reused id does not release the hold")
        let due = try isDue(f, id)
        #expect(!due)
    }
}
