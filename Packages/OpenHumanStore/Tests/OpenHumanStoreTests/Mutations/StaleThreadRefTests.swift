import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

// A thread row id can be handed to a new thread after the old one is deleted. A ref kept from before (an undo, a stale
// selection) carries the old Gmail thread id and must not act on the thread that now holds the row.
@Suite struct StaleThreadRefTests {
    private func staleRef(for live: ThreadRef) -> ThreadRef {
        ThreadRef(accountID: live.accountID, rowID: live.rowID, gmailThreadID: GmailThreadID("deleted-thread"))
    }

    @Test func labelAndTrashActionsIgnoreARefWhoseRowNowHoldsAnotherThread() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        let stale = staleRef(for: refs[0])

        let archive = try f.store.apply(.archive([stale]), origin: .app)
        #expect(archive.operationIDs.isEmpty)
        let trash = try f.store.apply(.trash([stale]), origin: .app)
        #expect(trash.operationIDs.isEmpty)
        let star = try f.store.apply(.star([stale]), origin: .app)
        #expect(star.operationIDs.isEmpty)
        let label = try f.store.apply(.modifyLabels([stale], add: [GmailLabelID("UNREAD")], remove: [GmailLabelID("INBOX")]),
                                      origin: .app)
        #expect(label.operationIDs.isEmpty)

        let inbox = try f.inbox()
        #expect(Set(inbox) == ["t1", "t2"])
        let pending = try f.ops()
        #expect(pending.isEmpty)
    }

    @Test func aMixedBatchActsOnlyOnTheRefsThatStillMatch() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        let receipt = try f.store.apply(.archive([staleRef(for: refs[0]), refs[1]]), origin: .app)
        let opID = try #require(receipt.operationIDs.first)
        let op = try f.op(opID)
        #expect(op.payload == .modifyLabels(ids: [GmailMessageID("m2")], add: [], remove: [GmailLabelID("INBOX")], addNames: []))
        let inbox = try f.inbox()
        #expect(inbox == ["t1"])
    }

    @Test func snoozeReminderAndNewLabelIgnoreAStaleRef() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let stale = staleRef(for: refs[0])

        let snooze = try f.store.apply(.snooze([stale], until: Date().addingTimeInterval(3_600)), origin: .app)
        #expect(snooze.operationIDs.isEmpty)
        let snoozed = try f.snoozeRow("t1")
        #expect(snoozed == nil)

        let remind = try f.store.apply(.setReminder(stale, dueAt: Date().addingTimeInterval(3_600), condition: .always),
                                       origin: .app)
        #expect(remind.operationIDs.isEmpty)
        let reminders = try f.reminders("t1")
        #expect(reminders.isEmpty)

        let create = try f.store.apply(.createLabel(f.account, name: "Projects", applyTo: [stale]), origin: .app)
        let ops = try f.ops()
        #expect(ops.allSatisfy { $0.kind == .createLabel })
        #expect(create.undo == nil)
        let inbox = try f.inbox()
        #expect(inbox == ["t1"])
    }
}
