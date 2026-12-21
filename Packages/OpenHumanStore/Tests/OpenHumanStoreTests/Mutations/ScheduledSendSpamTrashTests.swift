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

    private func pastSendTime(_ f: MutationFixture, _ id: DraftID) throws {
        let past = epochMillis(Date().addingTimeInterval(-60))
        try f.store.write { db in
            try db.execute(sql: "UPDATE drafts SET send_at = ? WHERE draft_uuid = ?", arguments: [past, id.rawValue])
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
        #expect(held.lastError == (spam ? ScheduledSendHolds.spamError : ScheduledSendHolds.trashError))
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
        #expect(row.lastError == ScheduledSendHolds.passedError)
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
                #expect(row.state == .failed && row.lastError == ScheduledSendHolds.passedError)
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
        #expect(heldRow?.lastError == (spam ? ScheduledSendHolds.spamError : ScheduledSendHolds.trashError))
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
}
