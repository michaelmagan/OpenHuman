import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

/// A reminder kept on this device and not yet moved to Gmail labels has nothing in Gmail for a cancelled op to bring
/// back. Undo of a change that retired it, made at once, puts it back as the label reminder it migrates to.
@Suite struct LocalReminderUndoTests {
    private let marker = OHGmailLabels.reminder

    private func archivedWithLocalReminder(_ condition: ReminderCondition = .always) throws -> (MutationFixture, ThreadRef) {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: [])])
        let ref = try f.ref("t1")
        try f.store.write { db in _ = try ReminderMutations.set(ref, dueAt: ten, condition: condition, in: db) }
        return (f, ref)
    }

    private func key(_ f: MutationFixture, _ name: String) throws -> String {
        let row = try f.raw("SELECT key FROM labels WHERE name = ?", [name]).first
        return try #require(row?["key"] as String?)
    }

    private func expectReminderAtTen(_ f: MutationFixture, stamp: String = snooze10, unread: Bool = false,
                                     sourceLocation: SourceLocation = #_sourceLocation) throws {
        let (kMark, kStamp) = (try key(f, marker), try key(f, stamp))
        let expected: Set<String> = unread ? [kMark, kStamp, "UNREAD"] : [kMark, kStamp]
        #expect(try f.server("m1") == expected, sourceLocation: sourceLocation)
        #expect(try f.inbox().isEmpty, "the reminder holds it out of the Inbox", sourceLocation: sourceLocation)
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten), sourceLocation: sourceLocation)
        #expect(try f.view(.reminders) == ["t1"], sourceLocation: sourceLocation)
    }

    @Test func cancelThenUndoAtOnceKeepsTheReminder() throws {
        let (f, ref) = try archivedWithLocalReminder()
        let receipt = try f.store.apply(.cancelReminder(ref), origin: .app)
        #expect(try f.inbox() == ["t1"], "Cancel reminder moves it back to the Inbox")
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        try expectReminderAtTen(f)
    }

    @Test func cancelThenUndoKeepsIfNoReply() throws {
        let (f, ref) = try archivedWithLocalReminder(.ifNoReply)
        let receipt = try f.store.apply(.cancelReminder(ref), origin: .app)
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        try expectReminderAtTen(f, stamp: snooze10 + ScheduleLabel.noReplySuffix)
    }

    @Test func cancelSyncedThenUndoKeepsTheReminder() throws {
        let (f, ref) = try archivedWithLocalReminder()
        let receipt = try f.store.apply(.cancelReminder(ref), origin: .app)
        try f.drain()
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        // Undo is never a mark-read: the unread mark the return added in Gmail stays
        try expectReminderAtTen(f, unread: true)
    }

    @Test func doneThenUndoAtOnceKeepsTheReminder() throws {
        let (f, ref) = try archivedWithLocalReminder()
        let receipt = try f.store.apply(.clearSnooze([ref]), origin: .app)
        #expect(try f.view(.reminders).isEmpty && f.inbox().isEmpty)
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        try expectReminderAtTen(f)
    }

    @Test func resetThenUndoAtOnceKeepsTheEarlierTime() throws {
        let (f, ref) = try archivedWithLocalReminder()
        let receipt = try f.store.apply(.snooze([ref], until: nine), origin: .app)
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        try expectReminderAtTen(f)
    }

    @Test func redoAfterUndoCancelsAgain() throws {
        let (f, ref) = try archivedWithLocalReminder()
        let receipt = try f.store.apply(.cancelReminder(ref), origin: .app)
        let undone = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        _ = try #require(try f.store.undo(undone, origin: .app))
        try f.drain()
        #expect(try f.view(.reminders).isEmpty)
        #expect(try f.inbox() == ["t1"])
    }
}
