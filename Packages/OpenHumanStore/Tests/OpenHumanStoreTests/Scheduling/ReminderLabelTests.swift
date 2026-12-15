import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

private let alwaysNine = "OpenHuman/Reminder/20261012T0900Z"
private let alwaysTen = "OpenHuman/Reminder/20261012T1000Z"

/// Reminders are Gmail labels; the `reminders` table is derived from them, so two installs of one account agree.
@Suite struct ReminderLabelTests {
    private func reminderID(_ thread: String, _ label: String) -> String {
        ReminderIdentity.id(accountEmail: "me@example.com", gmailThreadID: thread, labelName: label)
    }

    private func legacyRow(_ f: MutationFixture, thread: String, due: Date, condition: String = "always") throws -> String {
        let ref = try f.ref(thread)
        let id = UUID().uuidString
        try f.store.write { db in
            try db.execute(sql: """
                INSERT INTO reminders (reminder_id, tid, account_id, gmail_thread_id, set_at, due_at, condition, anchor_message_id, state)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'm1', 'active')
                """, arguments: [id, ref.rowID.rawValue, f.account.rawValue, thread, 1_790_000_000_000,
                                 epochMillis(due), condition])
        }
        return id
    }

    @Test func settingAReminderAddsItsLabelAndTheRowGetsTheSharedId() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.setReminder(refs[0], dueAt: nine, condition: .always), origin: .app)
        let ops = try f.ops()
        #expect(ops.map(\.kind) == [.createLabel, .modifyLabels])
        #expect(ops[0].payload == .createLabel(name: alwaysNine))
        try f.drain()
        let key = try #require(try f.raw("SELECT key FROM labels WHERE name = ?", [alwaysNine]).first?["key"] as String?)
        #expect(try f.server("m1").contains(key) && f.effective("m1").contains(key))
        let row = try #require(try f.reminders("t1").first)
        #expect(row["reminder_id"] as String == reminderID("t1", alwaysNine))
        #expect(try f.reminders("t1").count == 1 && row["state"] as String == "active")
    }

    @Test func aSecondInstallDerivesTheSameReminderFromTheLabelAlone() throws {
        let a = try MutationFixture()
        let refs = try a.seed(1)
        _ = try a.store.apply(.setReminder(refs[0], dueAt: nine, condition: .ifNoReply), origin: .app)
        try a.drain()
        let name = try #require(try a.raw("SELECT name FROM labels WHERE name LIKE 'OpenHuman/ReminderIfNoReply/%'").first?["name"] as String?)
        let aRow = try #require(try a.reminders("t1").first)

        let b = try MutationFixture()
        try b.labels([("L_r", name)])
        try b.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "UNREAD", "L_r"])])
        let bRow = try #require(try b.reminders("t1").first)
        #expect(bRow["reminder_id"] as String == aRow["reminder_id"] as String)
        #expect(bRow["due_at"] as Int64 == epochMillis(nine) && bRow["condition"] as String == "if_no_reply")
        #expect(bRow["set_at"] as Int64 == aRow["set_at"] as Int64)
        #expect(bRow["anchor_message_id"] as String? == "m1")
        #expect(try b.store.thread(b.ref("t1"))?.reminderAt == nine && b.ops().isEmpty)
    }

    @Test func anIfNoReplyAnchorIsTheLatestMessageBeforeTheSetMinute() throws {
        let f = try MutationFixture()
        let setMinute = ScheduleStamp.floorToMinute(Date(timeIntervalSince1970: 1_790_000_000 + 600))
        let name = ScheduleLabel(kind: .reminderIfNoReply, due: nine, setAt: setMinute).name
        try f.labels([("L_r", name)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("m2", thread: "t1", minutes: 9, labels: ["INBOX"]),
                      .fixture("m3", thread: "t1", minutes: 20, labels: ["INBOX", "L_r"])])
        #expect(try f.reminders("t1").first?["anchor_message_id"] as String? == "m2")
    }

    @Test func aLabelThatVanishesCancelsTheRowWithoutAnyEffect() throws {
        let f = try MutationFixture()
        try f.labels([("L_r", alwaysNine)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "L_r"])])
        #expect(try f.store.activeReminders(account: f.account, limit: 5).count == 1)
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"], history: 2)])
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"])
        #expect(try f.store.activeReminders(account: f.account, limit: 5).isEmpty && f.ops().isEmpty)
        #expect(try f.store.thread(f.ref("t1"))?.reminderAt == nil)
    }

    @Test func aFinishedReminderIsNotRevivedByAStaleLabel() throws {
        let f = try MutationFixture()
        try f.labels([("L_r", alwaysNine)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "L_r"])])
        let id = try #require(try f.store.activeReminders(account: f.account, limit: 5).first?.reminder.id)
        _ = try f.store.fireReminder(id, now: nine, satisfied: true)
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "L_r"], history: 3)])
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["satisfied"])
    }

    @Test func firingRemovesTheLabelInTheSameOperationAsTheInboxMove() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.archive(refs), origin: .app)
        _ = try f.store.apply(.setReminder(refs[0], dueAt: nine, condition: .always), origin: .app)
        try f.drain()
        let key = try #require(try f.raw("SELECT key FROM labels WHERE name = ?", [alwaysNine]).first?["key"] as String?)
        let id = try #require(try f.store.activeReminders(account: f.account, limit: 5).first?.reminder.id)
        #expect(try f.store.reminderLabelName(id) == alwaysNine)
        let receipt = try #require(try f.store.fireReminder(id, now: nine, satisfied: false))
        #expect(receipt.operationIDs.count == 1)
        #expect(try f.op(receipt.operationIDs[0]).payload
            == .modifyLabels(ids: [GmailMessageID("m1")], add: [GmailLabelID("INBOX")], remove: [GmailLabelID(key)], addNames: []))
        try f.drain()
        #expect(try !f.server("m1").contains(key) && f.server("m1").contains("INBOX"))
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["fired"])
    }

    @Test func satisfyingAReminderAlsoRemovesItsLabel() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.setReminder(refs[0], dueAt: nine, condition: .always), origin: .app)
        try f.drain()
        let key = try #require(try f.raw("SELECT key FROM labels WHERE name = ?", [alwaysNine]).first?["key"] as String?)
        let id = try #require(try f.store.activeReminders(account: f.account, limit: 5).first?.reminder.id)
        #expect(try f.store.fireReminder(id, now: nine, satisfied: true) == nil)
        let pending = try f.ops([.pending])
        #expect(pending.count == 1 && pending[0].payload == .modifyLabels(ids: [GmailMessageID("m1")], add: [],
                                                                         remove: [GmailLabelID(key)], addNames: []))
    }

    @Test func cancellingAfterTheLabelExistsRemovesIt() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.setReminder(refs[0], dueAt: nine, condition: .always), origin: .app)
        try f.drain()
        let key = try #require(try f.raw("SELECT key FROM labels WHERE name = ?", [alwaysNine]).first?["key"] as String?)
        let cancel = try f.store.apply(.cancelReminder(refs[0]), origin: .app)
        #expect(cancel.operationIDs.count == 1)
        try f.drain()
        #expect(try !f.server("m1").contains(key))
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"])
    }

    @Test func replacingAReminderSwapsTheLabelsInOneOperation() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.setReminder(refs[0], dueAt: nine, condition: .always), origin: .app)
        try f.drain()
        let nineKey = try #require(try f.raw("SELECT key FROM labels WHERE name = ?", [alwaysNine]).first?["key"] as String?)
        let replace = try f.store.apply(.setReminder(refs[0], dueAt: ten, condition: .always), origin: .app)
        #expect(replace.operationIDs.count == 2)
        try f.drain()
        let tenKey = try #require(try f.raw("SELECT key FROM labels WHERE name = ?", [alwaysTen]).first?["key"] as String?)
        let server = try f.server("m1")
        #expect(server.contains(tenKey) && !server.contains(nineKey))
        #expect(try f.store.activeReminders(account: f.account, limit: 5).map(\.reminder.dueAt) == [ten])
    }

    @Test func duplicateLabelsFromTwoInstallsKeepTheEarliestAndTheOtherIsTrimmed() throws {
        let f = try MutationFixture()
        try f.labels([("L_9", alwaysNine), ("L_10", alwaysTen)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "L_10", "L_9"])])
        #expect(try f.store.activeReminders(account: f.account, limit: 5).map(\.reminder.dueAt) == [nine])
        let ops = try f.store.normalizeReminderLabels(account: f.account)
        #expect(ops.count == 1)
        #expect(try f.op(ops[0]).payload == .modifyLabels(ids: [GmailMessageID("m1")], add: [], remove: [GmailLabelID("L_10")],
                                                          addNames: []))
        #expect(try f.store.normalizeReminderLabels(account: f.account).isEmpty, "the removal is already queued")
    }

    @Test func aLocalOnlyReminderGetsItsLabelOnceAndKeepsItsHistory() throws {
        let f = try MutationFixture()
        _ = try f.seed(1)
        let old = try legacyRow(f, thread: "t1", due: nine)
        #expect(try f.store.migrateLocalReminders(account: f.account) == 1)
        let row = try #require(try f.reminders("t1").first)
        #expect(row["reminder_id"] as String == reminderID("t1", alwaysNine) && row["reminder_id"] as String != old)
        #expect(row["set_at"] as Int64 == 1_790_000_000_000 && row["anchor_message_id"] as String? == "m1")
        #expect(try f.reminders("t1").count == 1 && f.ops().map(\.kind) == [.createLabel, .modifyLabels])
        #expect(try f.ops().allSatisfy { $0.origin == .scheduler })
        #expect(try f.store.migrateLocalReminders(account: f.account) == 0)
        #expect(try f.ops().count == 2, "a second run changes nothing")
        try f.drain()
        #expect(try f.store.migrateLocalReminders(account: f.account) == 0 && f.ops([.pending]).isEmpty)
        #expect(try f.store.activeReminders(account: f.account, limit: 5).count == 1)
    }

    @Test func aLocalOnlyIfNoReplyReminderMigratesWithItsSetStamp() throws {
        let f = try MutationFixture()
        _ = try f.seed(1)
        _ = try legacyRow(f, thread: "t1", due: nine, condition: "if_no_reply")
        #expect(try f.store.migrateLocalReminders(account: f.account) == 1)
        let expected = ScheduleLabel(kind: .reminderIfNoReply, due: nine,
                                     setAt: Date(timeIntervalSince1970: 1_790_000_000)).name
        #expect(try f.ops()[0].payload == .createLabel(name: expected))
        #expect(try f.reminders("t1").first?["reminder_id"] as String? == reminderID("t1", expected))
    }

    @Test func aLocalOnlyReminderSurvivesRederivationUntilItIsMigrated() throws {
        let f = try MutationFixture()
        _ = try f.seed(1)
        let old = try legacyRow(f, thread: "t1", due: nine)
        try f.upsert([.fixture("m9", thread: "t1", minutes: 9, labels: ["INBOX"])])
        #expect(try f.reminders("t1").map { $0["reminder_id"] as String } == [old])
        #expect(try f.reminders("t1").first?["state"] as String? == "active")
    }

    @Test func migrationWritesNothingOnAReadOnlyStore() throws {
        let (writer, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let account = try writer.addAccount(email: "me@example.com", displayName: nil, scopes: [])
        try writer.upsertLabels(OpenHumanStoreTesting.systemLabels, account: account, removeMissing: false)
        _ = try writer.upsertMessages([.fixture("m1", thread: "t1", labels: ["INBOX"])], account: account, generation: 1)
        let ref = try #require(try writer.thread(account: account, gmailThreadID: GmailThreadID("t1")))
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO reminders (reminder_id, tid, account_id, gmail_thread_id, set_at, due_at, condition, state)
                VALUES ('local-1', ?, ?, 't1', 0, ?, 'always', 'active')
                """, arguments: [ref.rowID.rawValue, account.rawValue, epochMillis(nine)])
        }
        try writer.close()
        let (reader, _) = try openTemp(readOnly: true, dir: dir)
        #expect(try reader.migrateLocalReminders(account: account) == 0)
        #expect(try reader.normalizeReminderLabels(account: account).isEmpty)
        #expect(try reader.read { try String.fetchAll($0, sql: "SELECT reminder_id FROM reminders") } == ["local-1"])
        #expect(try reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM pending_operations") } == 0)
    }

    @Test func migrationSkipsAnAccountThatIsNotActive() throws {
        let f = try MutationFixture()
        _ = try f.seed(1)
        let old = try legacyRow(f, thread: "t1", due: nine)
        try f.store.write { db in
            try db.execute(sql: "UPDATE accounts SET status = 'disabled' WHERE account_id = ?", arguments: [f.account.rawValue])
        }
        #expect(try f.store.migrateLocalReminders(account: f.account) == 0)
        #expect(try f.reminders("t1").map { $0["reminder_id"] as String } == [old] && f.ops().isEmpty)
    }

    @Test func droppingAReminderFinishedElsewhereHasNoEffect() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.setReminder(refs[0], dueAt: nine, condition: .always), origin: .app)
        try f.drain()
        let id = try #require(try f.store.activeReminders(account: f.account, limit: 5).first?.reminder.id)
        try f.store.dropReminderFinishedElsewhere(id)
        #expect(try f.reminders("t1").map { $0["state"] as String } == ["cancelled"])
        #expect(try f.ops([.pending]).isEmpty)
    }
}
