import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct RemindLabelTests {
    @Test func aReminderWritesTheNewPrefixAndReplacesLegacyLabels() throws {
        let f = try MutationFixture()
        try f.labels([("L_old", legacySnooze9), ("L_oldmark", OHGmailLabels.snoozed), ("L_ret", OHGmailLabels.reminderReturned)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "L_old", "L_oldmark", "L_ret", "UNREAD"])])
        let t1 = try f.ref("t1")
        let receipt = try f.store.apply(.setReminder(t1, dueAt: ten, condition: .ifNoReply), origin: .app)
        let modify = try f.op(try #require(receipt.operationIDs.last))
        guard case let .modifyLabels(ids, add, remove, names) = modify.payload else {
            Issue.record("payload")
            return
        }
        #expect(ids == [GmailMessageID("m1")] && add.isEmpty)
        #expect(Set(names) == [OHGmailLabels.reminder, "OpenHuman/Reminder/20261012T1000Z-noreply"])
        #expect(Set(remove.map(\.rawValue)) == ["INBOX", "L_old", "L_oldmark", "L_ret"])
        #expect(receipt.undo == .snooze([t1], until: nine), "the legacy snooze was a plain reminder")
        let row = try #require(try f.snoozeRow("t1"))
        #expect(row["label_name"] as String? == "OpenHuman/Reminder/20261012T1000Z-noreply")
    }

    @Test func somedayHasNoTimeAndNeverArmsTheTimer() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.snooze(refs, until: ScheduleLabel.somedayDue), origin: .app)
        #expect(try f.snoozeRow("t1")?["label_name"] as String? == "OpenHuman/Reminder/Someday")
        #expect(try f.store.nextDueTime(account: f.account, kinds: [.snooze]) == nil)
        #expect(try f.view(.reminders) == ["t1"] && f.inbox().isEmpty)
        let rows = try f.store.activeReminderRows(account: f.account)
        #expect(rows.map(\.labelName) == ["OpenHuman/Reminder/Someday"])
    }

    @Test func aLabelReminderReplacesALocalOneAndCancelEndsALocalOne() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        let set = try f.store.apply(.snooze([refs[0]], until: ten), origin: .app)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"])
        #expect(set.undo == .snooze([refs[0]], until: nine))
        try f.localReminder(refs[1], dueAt: nine, condition: .ifNoReply)
        let cancel = try f.store.apply(.cancelReminder(refs[1]), origin: .app)
        #expect(try f.reminders("t2").map { $0["state"] as String } == ["cancelled"])
        #expect(cancel.undo == .setReminder(refs[1], dueAt: nine, condition: .ifNoReply))
        #expect(try f.inbox().contains("t2"))
    }

    @Test func settingAReminderCancelsAQueuedSchedulerChangeForTheThread() throws {
        let f = try MutationFixture()
        try f.labels([("L_mark", OHGmailLabels.reminder), ("L_s9", snooze9)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["L_mark", "L_s9"])])
        let t1 = try f.ref("t1")
        let fire = try f.store.fireReminderLabels(t1, removeNames: [snooze9], messageIDs: [GmailMessageID("m1")], now: nine)
        let fireOp = try #require(fire.operationIDs.last)
        #expect(try f.inbox() == ["t1"])
        _ = try f.store.apply(.snooze([t1], until: ten), origin: .app)
        let cancelled = try f.op(fireOp)
        #expect(cancelled.status == .cancelled && cancelled.lastErrorCode == "superseded")
        #expect(try f.inbox().isEmpty && f.snoozeRow("t1")?["label_name"] as String? == snooze10)
    }

    @Test func aFireAddsTheReminderMarkerAndArchivingRemovesIt() throws {
        let f = try MutationFixture()
        try f.labels([("L_mark", OHGmailLabels.reminder), ("L_s9", snooze9), ("L_ret", OHGmailLabels.reminderReturned)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["L_mark", "L_s9"])])
        let t1 = try f.ref("t1")
        let fire = try f.store.fireReminderLabels(t1, removeNames: [snooze9], messageIDs: [GmailMessageID("m1")], now: nine)
        let fireOp = try f.op(try #require(fire.operationIDs.first))
        guard case let .modifyLabels(ids, add, remove, names) = fireOp.payload else {
            Issue.record("payload")
            return
        }
        #expect(ids == [GmailMessageID("m1")] && names.isEmpty)
        #expect(Set(add.map(\.rawValue)) == ["INBOX", "UNREAD", "L_ret"])
        #expect(Set(remove.map(\.rawValue)) == ["L_s9", "L_mark"])
        #expect(try f.threadRow("t1")["sort_boost_at"] as Int64? == epochMillis(nine))
        let item = try #require(try f.store.thread(t1))
        #expect(item.returnedByReminder)
        try f.drain()
        let done = try f.store.apply(.archive([t1]), origin: .app)
        guard case let .modifyLabels(_, _, archived, _) = try f.op(done.operationIDs[0]).payload else {
            Issue.record("payload")
            return
        }
        #expect(Set(archived.map(\.rawValue)) == ["INBOX", "L_ret"])
    }

    @Test func theReminderChipFollowsTheNewestMessageInTheInbox() throws {
        let f = try MutationFixture()
        try f.labels([("L_ret", OHGmailLabels.reminderReturned)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "L_ret"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["L_ret"])])
        let returned = try #require(try f.store.thread(f.ref("t1")))
        #expect(returned.returnedByReminder)
        let archived = try #require(try f.store.thread(f.ref("t2")))
        #expect(!archived.returnedByReminder, "out of the Inbox")
        try f.upsert([.fixture("m3", thread: "t1", minutes: 3, labels: ["INBOX", "UNREAD"], from: "bob@example.com")])
        let replied = try #require(try f.store.thread(f.ref("t1")))
        #expect(!replied.returnedByReminder, "a later message is now why the thread is at the top")
    }

    @Test func tidyRemovesTheMarkerFromThreadsArchivedElsewhere() throws {
        let f = try MutationFixture()
        try f.labels([("L_ret", OHGmailLabels.reminderReturned)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["L_ret"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX", "L_ret"])])
        #expect(try f.store.tidyReturnedLabels(account: f.account, limit: 50) == 1)
        let ops = try f.ops([.pending])
        #expect(ops.count == 1 && ops[0].origin == .scheduler)
        #expect(ops[0].payload == .modifyLabels(ids: [GmailMessageID("m1")], add: [], remove: [GmailLabelID("L_ret")], addNames: []))
        #expect(try f.store.tidyReturnedLabels(account: f.account, limit: 50) == 0, "the pending change is not queued twice")
    }

    @Test func bothListsAndSearchShowEveryReminder() throws {
        let f = try MutationFixture()
        let refs = try f.seed(3)
        _ = try f.store.apply(.snooze([refs[0]], until: ten), origin: .app)
        try f.localReminder(refs[1], dueAt: nine, condition: .always)
        let reminders = try f.view(.reminders)
        let snoozed = try f.view(.snoozed)
        #expect(Set(reminders) == ["t1", "t2"] && Set(snoozed) == ["t1", "t2"])
    }

    @Test func theRemindersSwitchStaysOffOnlyWhenBothOldSwitchesWereOff() throws {
        let off = try MutationFixture()
        try off.store.setSetting(.schedulerSnoozeEnabled, false, scope: .global)
        try off.store.setSetting(.schedulerRemindersEnabled, false, scope: .global)
        try off.store.unifyReminderSchedulerSetting()
        #expect(try off.store.setting(.schedulerRemindersEnabled, scope: .global) == false)

        let on = try MutationFixture()
        try on.store.setSetting(.schedulerRemindersEnabled, false, scope: .global)
        try on.store.unifyReminderSchedulerSetting()
        #expect(try on.store.setting(.schedulerRemindersEnabled, scope: .global) == true)
        try on.store.setSetting(.schedulerRemindersEnabled, false, scope: .global)
        try on.store.unifyReminderSchedulerSetting()
        #expect(try on.store.setting(.schedulerRemindersEnabled, scope: .global) == false, "only once")
    }
}

@Suite struct ReminderMigrationTests {
    private struct Interrupted: Error {}

    private func journal(_ f: MutationFixture) throws -> [String: ReminderMigration.Entry] {
        try f.store.read { try ReminderMigration.load(account: f.account.rawValue, in: $0) }
    }

    private func reminderID(_ f: MutationFixture, _ thread: String) throws -> String {
        try #require(try f.reminders(thread).first?["reminder_id"] as String?)
    }

    private func pendingModifies(_ f: MutationFixture) throws -> [OperationItem] {
        try f.ops([.pending]).filter { $0.kind == .modifyLabels }
    }

    @Test func aLocalReminderLeavesOnlyOnceGmailHoldsItsLabel() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        let first = try f.store.migrateLocalReminders(account: f.account)
        #expect(first == ReminderMigrationReport(queued: 1, confirmed: 0, retired: 0, failed: 0))
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["active"], "kept until Gmail holds the label")
        #expect(try f.inbox() == ["t2"] && f.view(.reminders) == ["t1"])

        let again = try f.store.migrateLocalReminders(account: f.account)
        #expect(again.queued == 0)
        #expect(try pendingModifies(f).count == 1, "a queued entry is checked, never queued twice")

        try f.drain()
        let done = try f.store.migrateLocalReminders(account: f.account)
        #expect(done.confirmed == 1)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"])
        #expect(try f.snoozeRow("t1")?["label_name"] as String? == snooze9)
        #expect(try f.store.isReminderMigrationDone(account: f.account))
        let rerun = try f.store.migrateLocalReminders(account: f.account)
        #expect(rerun == ReminderMigrationReport(queued: 0, confirmed: 0, retired: 0, failed: 0))
    }

    @Test func anInterruptedStepLeavesNothingBehindAndRunsAgain() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        let id = try reminderID(f, "t1")
        let account = f.account.rawValue
        #expect(throws: Interrupted.self) {
            try f.store.write { db in
                _ = try ReminderMigration.step(id, account: account, in: db)
                throw Interrupted()
            }
        }
        #expect(try f.ops().isEmpty && journal(f).isEmpty && f.inbox() == ["t1"])
        let report = try f.store.migrateLocalReminders(account: f.account)
        let modifies = try pendingModifies(f)
        #expect(report.queued == 1 && modifies.count == 1)
        #expect(try journal(f)[id]?.status == .queued)
    }

    @Test func threeFailedAttemptsKeepTheReminderOnThisMac() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        let id = try reminderID(f, "t1")
        func failQueued() throws {
            try f.store.write { db in
                try db.execute(sql: "UPDATE pending_operations SET status = 'failed' WHERE kind = 'modify_labels' AND status = 'pending'")
            }
        }
        for attempt in 1...3 {
            #expect(try f.store.migrateLocalReminders(account: f.account).queued == 1, "attempt \(attempt)")
            try failQueued()
            #expect(try f.store.migrateLocalReminders(account: f.account).failed == 1)
            #expect(try journal(f)[id]?.attempts == attempt)
        }
        let last = try f.store.migrateLocalReminders(account: f.account)
        #expect(last.queued == 0 && last.failed == 1)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["active"])
        #expect(try f.store.localOnlyReminderIDs(account: f.account) == [id])
        #expect(try f.store.isReminderMigrationDone(account: f.account))
    }

    @Test func theEarlierTimeWinsAgainstAReminderAlreadyInGmail() throws {
        let f = try MutationFixture()
        try f.labels([("L_mark", OHGmailLabels.reminder), ("L_s9", snooze9), ("L_s10", snooze10)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["L_mark", "L_s9"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["L_mark", "L_s10"])])
        try f.localReminder(try f.ref("t1"), dueAt: ten, condition: .always)
        try f.localReminder(try f.ref("t2"), dueAt: nine, condition: .always)
        let report = try f.store.migrateLocalReminders(account: f.account)
        #expect(report.confirmed == 1 && report.queued == 1)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"], "Gmail already holds the earlier time")
        let modify = try #require(try pendingModifies(f).first)
        guard case let .modifyLabels(ids, add, remove, names) = modify.payload else {
            Issue.record("payload")
            return
        }
        #expect(ids == [GmailMessageID("m2")] && remove.contains(GmailLabelID("L_s10")))
        #expect(add.contains(GmailLabelID("L_s9")) && names.isEmpty, "the earlier stamp already exists in Gmail")
        #expect(try f.snoozeRow("t2")?["label_name"] as String? == snooze9)
    }

    @Test func anOnlyIfNoReplyReminderWithAReplyIsSatisfied() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["SENT"], from: "me@example.com", to: ["bob@example.com"])])
        try f.localReminder(try f.ref("t1"), dueAt: nine, condition: .ifNoReply)
        try f.upsert([.fixture("m2", thread: "t1", minutes: 2, labels: ["INBOX", "UNREAD"], from: "bob@example.com")])
        let report = try f.store.migrateLocalReminders(account: f.account)
        let remaining = try f.ops()
        #expect(report.retired == 1 && remaining.isEmpty)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["satisfied"])
    }

    @Test func onlyIfNoReplyLabelsOnlyTheMessagesUpToTheAnchor() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"], from: "bob@example.com")])
        try f.localReminder(try f.ref("t1"), dueAt: nine, condition: .ifNoReply)
        try f.upsert([.fixture("m2", thread: "t1", minutes: 2, labels: ["SENT"], from: "me@example.com")])
        #expect(try f.store.migrateLocalReminders(account: f.account).queued == 1)
        let modifies = try pendingModifies(f)
        #expect(modifies.count == 1)
        guard case let .modifyLabels(ids, _, _, names) = try #require(modifies.first).payload else {
            Issue.record("payload")
            return
        }
        #expect(ids == [GmailMessageID("m1")])
        #expect(names.contains("OpenHuman/Reminder/20261012T0900Z-noreply"))
    }

    @Test func aGarbageCollectedOpIsQueuedAgain() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        _ = try f.store.migrateLocalReminders(account: f.account)
        let id = try reminderID(f, "t1")
        let op = try #require(try journal(f)[id]?.opID)
        // Only finished changes are garbage-collected, and finishing one already undid its local labels
        try f.store.write { db in
            let linked = try MailStore.linkedMessages(op: op, in: db)
            try db.execute(sql: "UPDATE pending_operations SET status = 'cancelled', updated_at = 0 WHERE op_id = ?",
                           arguments: [op])
            try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ?", arguments: [op])
            try LabelOverlay.recompute(mids: Set(linked.map(\.mid)), in: db)
            try ThreadAggregator.refresh(tids: Set(linked.map(\.tid)), in: db)
        }
        try f.store.garbageCollectOperations(now: Date())
        let left = try f.ops()
        #expect(left.allSatisfy { $0.id.rawValue != op })
        #expect(try f.store.migrateLocalReminders(account: f.account).failed == 1)
        #expect(try f.store.migrateLocalReminders(account: f.account).queued == 1)
        #expect(try journal(f)[id]?.status == .queued)
    }

    @Test func aThreadWithNothingVisibleEndsItsReminder() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["TRASH"], history: 2)])
        #expect(try f.store.migrateLocalReminders(account: f.account).retired == 1)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"] && f.ops().isEmpty)
    }

    private func reminderStream(_ f: MutationFixture) throws -> [ReminderSummary] {
        try f.store.read { db in try MailStore.reminderSummaries(account: f.account, limit: 50, in: db) }
    }

    @Test func theRemindersStreamHoldsLabelRemindersSoTheyAreNotifiedOnTime() throws {
        let f = try MutationFixture()
        let refs = try f.seed(4)
        try f.labels([("L_old", legacySnooze9), ("L_oldmark", OHGmailLabels.snoozed)])
        try f.upsert([.fixture("m9", thread: "t9", minutes: 9, labels: ["L_old", "L_oldmark"])])
        _ = try f.store.apply(.setReminder(refs[0], dueAt: ten, condition: .ifNoReply), origin: .app)
        _ = try f.store.apply(.snooze([refs[1]], until: nine), origin: .app)
        _ = try f.store.apply(.snooze([refs[2]], until: ScheduleLabel.somedayDue), origin: .app)
        _ = try f.localReminder(refs[3], dueAt: ten.addingTimeInterval(60), condition: .always)
        let list = try reminderStream(f)
        #expect(list.map(\.ref.gmailThreadID.rawValue) == ["t2", "t1", "t4", "t3"], "older snooze stamps are left out")
        #expect(list.map(\.reminder.dueAt) == [nine, ten, ten.addingTimeInterval(60), ScheduleLabel.somedayDue])
        #expect(list.map(\.reminder.condition) == [.always, .ifNoReply, .always, .always])
        #expect(list.map { $0.reminder.id.hasPrefix("label.") } == [true, true, false, true])
        #expect(list[0].reminder.id == MailStore.labelReminderID(refs[1], labelName: snooze9))
    }

    @Test func aLabelReminderLeavesTheStreamWhenItEndsOrChanges() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        _ = try f.store.apply(.snooze([refs[0]], until: nine), origin: .app)
        _ = try f.store.apply(.snooze([refs[1]], until: nine), origin: .app)
        let before = try reminderStream(f).map(\.reminder.id)
        _ = try f.store.apply(.snooze([refs[0]], until: ten), origin: .app)
        _ = try f.store.apply(.unsnooze([refs[1]]), origin: .app)
        let after = try reminderStream(f)
        #expect(after.map(\.ref.gmailThreadID.rawValue) == ["t1"])
        #expect(after.first?.reminder.dueAt == ten)
        #expect(after.first.map { !before.contains($0.reminder.id) } == true, "a new time is a new notification")
    }

    @Test func aThreadWithALocalReminderNotYetMovedShowsItOnce() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.snooze([refs[0]], until: ten), origin: .app)
        _ = try f.localReminder(refs[0], dueAt: nine, condition: .always)
        let list = try reminderStream(f)
        #expect(list.count == 1)
        #expect(list.first?.reminder.dueAt == nine)
        #expect(list.first.map { !$0.reminder.id.hasPrefix("label.") } == true)
    }

    @Test func aLocalFireBeforeConfirmationCancelsTheQueuedMove() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.localReminder(refs[0], dueAt: nine, condition: .always)
        _ = try f.store.migrateLocalReminders(account: f.account)
        let id = try reminderID(f, "t1")
        let op = try #require(try journal(f)[id]?.opID)
        _ = try f.store.fireReminder(id, now: nine, satisfied: false)
        #expect(try f.op(OperationID(rawValue: op)).status == .cancelled)
        #expect(try journal(f).isEmpty && f.inbox() == ["t1"])
    }
}
