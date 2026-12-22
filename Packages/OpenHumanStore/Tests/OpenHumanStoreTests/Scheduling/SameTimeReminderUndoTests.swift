import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

/// Done and Cancel on several label reminders due at the same time end them in one change. Undo brings every one back
/// with its own condition, whatever the conditions are, and redo ends them again.
@Suite struct SameTimeReminderUndoTests {
    enum End: CaseIterable { case done, cancel }

    private static let noReply = snooze10 + ScheduleLabel.noReplySuffix

    /// Two conversations with label reminders at ten, synced to Gmail.
    private func remindersAtTen(_ conditions: [ReminderCondition]) throws -> (MutationFixture, [ThreadRef]) {
        let f = try MutationFixture()
        let refs = try f.seed(conditions.count)
        for (ref, condition) in zip(refs, conditions) {
            _ = try f.store.apply(.setReminder(ref, dueAt: ten, condition: condition), origin: .app)
        }
        try f.drain()
        return (f, refs)
    }

    private func end(_ how: End, _ refs: [ThreadRef], in f: MutationFixture) throws -> ActionReceipt {
        let receipt = try f.store.apply(how == .done ? .clearSnooze(refs) : .unsnooze(refs), origin: .app)
        #expect(try f.view(.reminders).isEmpty)
        #expect(try f.inbox().sorted() == (how == .done ? [] : ["t1", "t2"]))
        #expect(receipt.undo != nil, "the toast offers Undo only when the store can undo")
        return receipt
    }

    private func expectRestored(_ f: MutationFixture, stamps: [String],
                                sourceLocation: SourceLocation = #_sourceLocation) throws {
        for (i, stamp) in stamps.enumerated() {
            let row = try f.snoozeRow("t\(i + 1)")
            #expect(row?["label_name"] as String? == stamp, sourceLocation: sourceLocation)
            #expect(row?["wake_at"] as Int64? == epochMillis(ten), sourceLocation: sourceLocation)
        }
        #expect(try f.view(.reminders).sorted() == ["t1", "t2"], sourceLocation: sourceLocation)
        #expect(try f.inbox().isEmpty, "the reminders hold them out of the Inbox", sourceLocation: sourceLocation)
    }

    private func check(_ conditions: [ReminderCondition], stamps: [String], how: End, synced: Bool) throws {
        let (f, refs) = try remindersAtTen(conditions)
        let receipt = try end(how, refs, in: f)
        if synced { try f.drain() }
        let undone = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        try expectRestored(f, stamps: stamps)

        _ = try #require(try f.store.undo(undone, origin: .app), "redo")
        try f.drain()
        #expect(try f.view(.reminders).isEmpty)
        #expect(try f.snoozeRow("t1") == nil && f.snoozeRow("t2") == nil)
        #expect(try f.inbox().sorted() == (how == .done ? [] : ["t1", "t2"]))
    }

    @Test(arguments: End.allCases, [false, true])
    func twoIfNoReplyRemindersAtOneTimeComeBack(how: End, synced: Bool) throws {
        try check([.ifNoReply, .ifNoReply], stamps: [Self.noReply, Self.noReply], how: how, synced: synced)
    }

    @Test(arguments: End.allCases, [false, true])
    func aPlainAndAnIfNoReplyReminderAtOneTimeComeBack(how: End, synced: Bool) throws {
        try check([.always, .ifNoReply], stamps: [snooze10, Self.noReply], how: how, synced: synced)
    }

    /// Cancel on a selection whose reminders differ in time is undoable too.
    @Test func cancelOnRemindersAtDifferentTimesComesBack() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        _ = try f.store.apply(.snooze([refs[0]], until: nine), origin: .app)
        _ = try f.store.apply(.snooze([refs[1]], until: ten), origin: .app)
        try f.drain()
        let receipt = try f.store.apply(.unsnooze(refs), origin: .app)
        try f.drain()
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        #expect(try f.snoozeRow("t1")?["wake_at"] as Int64? == epochMillis(nine))
        #expect(try f.snoozeRow("t2")?["wake_at"] as Int64? == epochMillis(ten))
        #expect(try f.view(.reminders).sorted() == ["t1", "t2"] && f.inbox().isEmpty)
    }

    /// Done in Reminders on a conversation an older build left in the Inbox with a reminder kept on this device: the
    /// app ends the reminder, then archives. Undo runs in reverse and brings the reminder back as the label reminder it
    /// migrates to, as Cancel's undo does.
    @Test(arguments: [false, true])
    func doneOnAnInboxLocalReminderThenUndoKeepsIt(synced: Bool) throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.store.write { db in _ = try ReminderMutations.set(refs[0], dueAt: ten, condition: .ifNoReply, in: db) }
        #expect(try f.inbox() == ["t1"])
        let clear = try f.store.apply(.clearSnooze(refs), origin: .app)
        let archive = try f.store.apply(.archive(refs), origin: .app)
        #expect(try f.inbox().isEmpty && f.view(.reminders).isEmpty)
        if synced { try f.drain() }
        _ = try f.store.undo(archive, origin: .app)
        _ = try #require(try f.store.undo(clear, origin: .app))
        try f.drain()
        let row = try f.snoozeRow("t1")
        #expect(row?["label_name"] as String? == Self.noReply)
        #expect(try f.view(.reminders) == ["t1"])
    }
}
