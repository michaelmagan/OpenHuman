import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

/// Undo of a reminder reverses only what that reminder changed, message by message: read state, Inbox placement and
/// any earlier reminder come back, and a change made since, here or on another device, is kept. Undo is never a wake.
@Suite struct SnoozeExactUndoTests {
    private let marker = OHGmailLabels.reminder

    /// t1 read in the Inbox, t2 unread in the Inbox, t3 read and archived, t4 unread and archived.
    private let original: [String: Set<String>] = [
        "m1": ["INBOX"], "m2": ["INBOX", "UNREAD"], "m3": [], "m4": ["UNREAD"],
    ]

    private func mixedFixture() throws -> (MutationFixture, [ThreadRef]) {
        let f = try MutationFixture()
        try f.setting(markUnread: true)
        let messages: [MessageUpsert] = (1...4).map { i in
            let id = "m\(i)"
            return .fixture(id, thread: "t\(i)", minutes: i, labels: original[id]?.sorted() ?? [])
        }
        try f.upsert(messages)
        let refs = try (1...4).map { try f.ref("t\($0)") }
        return (f, refs)
    }

    private func expectOriginalState(_ f: MutationFixture, sourceLocation: SourceLocation = #_sourceLocation) throws {
        for (message, labels) in original {
            let effective = try f.effective(message)
            #expect(effective == labels, "\(message)", sourceLocation: sourceLocation)
        }
        let inbox = Set(try f.inbox())
        #expect(inbox == ["t1", "t2"], sourceLocation: sourceLocation)
        for thread in ["t1", "t2", "t3", "t4"] {
            let snooze = try f.snoozeRow(thread)
            let boost: Int64? = try f.threadRow(thread)["sort_boost_at"]
            #expect(snooze == nil, "\(thread) reminder", sourceLocation: sourceLocation)
            #expect(boost == nil, "\(thread) is not woken", sourceLocation: sourceLocation)
        }
    }

    private func addsUnread(_ f: MutationFixture, _ ids: [OperationID]) throws -> Bool {
        for id in ids {
            let item = try f.op(id)
            if case let .modifyLabels(_, add, _, _) = item.payload, add.contains(GmailLabelID("UNREAD")) { return true }
        }
        return false
    }

    private func key(_ f: MutationFixture, _ name: String) throws -> String {
        let row = try f.raw("SELECT key FROM labels WHERE name = ?", [name]).first
        return try #require(row?["key"] as String?)
    }

    /// A label change made on another device, as Gmail history reports it, after Gmail has echoed this Mac's changes.
    private func remote(_ f: MutationFixture, _ message: String, add: [String], remove: [String]) throws {
        try f.store.write { db in
            try db.execute(sql: """
                DELETE FROM pending_op_messages
                WHERE op_id IN (SELECT op_id FROM pending_operations WHERE status = 'succeeded')
                """)
        }
        _ = try f.store.applyLabelDeltas([LabelDelta(gmailMessageID: GmailMessageID(message), historyID: HistoryID(1_000_000),
                                                     added: add.map { GmailLabelID($0) },
                                                     removed: remove.map { GmailLabelID($0) }, fullSetIfKnown: nil)],
                                         account: f.account)
    }

    // MARK: Before and after sync

    @Test func undoBeforeSyncRestoresReadStateAndInboxPlacement() throws {
        let (f, refs) = try mixedFixture()
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        let snoozed = try f.view(.snoozed)
        #expect(Set(snoozed) == ["t1", "t2", "t3", "t4"])
        #expect(receipt.undo == .unsnooze(refs))

        let redo = try #require(try f.store.undo(receipt, origin: .app))
        #expect(redo.operationIDs.isEmpty && redo.undo == .snooze(refs, until: nine))
        let open = try f.ops([.pending, .inFlight])
        #expect(open.isEmpty)
        try expectOriginalState(f)

        let again = try #require(try f.store.undo(redo, origin: .app))
        let snoozedAgain = try f.view(.snoozed)
        #expect(!again.operationIDs.isEmpty && Set(snoozedAgain) == ["t1", "t2", "t3", "t4"])
        let unread = try addsUnread(f, again.operationIDs)
        #expect(!unread)
        try f.drain()
        let third = try #require(try f.store.undo(again, origin: .app))
        #expect(!third.operationIDs.isEmpty)
        try f.drain()
        try expectOriginalState(f)
    }

    @Test func undoAfterSyncRestoresReadStateAndInboxPlacementWithMarkUnreadOn() throws {
        let (f, refs) = try mixedFixture()
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let (kMark, k9) = (try key(f, marker), try key(f, snooze9))
        let m1 = try f.server("m1")
        #expect(m1 == [kMark, k9])

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        let unread = try addsUnread(f, undone.operationIDs)
        #expect(!undone.operationIDs.isEmpty && !unread, "undo is not a wake")
        try expectOriginalState(f)
        try f.drain()
        for (message, labels) in original {
            let server = try f.server(message)
            #expect(server == labels, "\(message)")
        }
        try expectOriginalState(f)
    }

    @Test func redoAfterSyncRemindsAgainAndTheNextUndoStillDoesNotWake() throws {
        let (f, refs) = try mixedFixture()
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let undone = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        let redone = try #require(try f.store.undo(undone, origin: .app))
        #expect(redone.undo == .clearSnooze(refs))
        try f.drain()
        let (kMark, k9) = (try key(f, marker), try key(f, snooze9))
        for message in original.keys {
            let server = try f.server(message)
            #expect(server == original[message, default: []].subtracting(["INBOX"]).union([kMark, k9]), "\(message)")
        }
        let undoneAgain = try #require(try f.store.undo(redone, origin: .app))
        let unread = try addsUnread(f, undoneAgain.operationIDs)
        #expect(!unread)
        try f.drain()
        try expectOriginalState(f)
    }

    // MARK: Mixed batches

    @Test func aMixedBatchOfRemindedAndNewConversationsUndoesEachOne() throws {
        let f = try MutationFixture()
        try f.setting(markUnread: true)
        try f.labels([("L_mark", marker), ("L_s10", snooze10)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["L_mark", "L_s10"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX"]),
                      .fixture("m3", thread: "t3", minutes: 3, labels: ["UNREAD"])])
        let refs = try ["t1", "t2", "t3"].map { try f.ref($0) }
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        #expect(receipt.undo == .clearSnooze(refs), "the toast offers Undo because Undo will act")
        try f.drain()

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        let unread = try addsUnread(f, undone.operationIDs)
        #expect(!unread)
        try f.drain()
        let (m1, m2, m3) = (try f.server("m1"), try f.server("m2"), try f.server("m3"))
        #expect(m1 == ["L_mark", "L_s10"])
        #expect(m2 == ["INBOX"])
        #expect(m3 == ["UNREAD"])
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten))
        let (t2, t3) = (try f.snoozeRow("t2"), try f.snoozeRow("t3"))
        #expect(t2 == nil && t3 == nil)
        let inbox = try f.inbox()
        #expect(inbox == ["t2"])
    }

    @Test func aMixedBatchUndoneBeforeSyncKeepsTheEarlierReminder() throws {
        let f = try MutationFixture()
        try f.labels([("L_mark", marker), ("L_s10", snooze10)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["L_mark", "L_s10"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX", "UNREAD"])])
        let refs = try ["t1", "t2"].map { try f.ref($0) }
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        _ = try #require(try f.store.undo(receipt, origin: .app))
        let open = try f.ops([.pending, .inFlight])
        #expect(open.isEmpty)
        let (m1, m2) = (try f.effective("m1"), try f.effective("m2"))
        #expect(m1 == ["L_mark", "L_s10"] && m2 == ["INBOX", "UNREAD"])
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten))
    }

    @Test func undoKeepsAnEarlierReminderThatHadNotReachedGmail() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.snooze(refs, until: ten), origin: .app)
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        let (kMark, k10) = (try key(f, marker), try key(f, snooze10))
        let m1 = try f.server("m1")
        #expect(m1 == [kMark, k10, "UNREAD"])
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten))
    }

    @Test func undoKeepsALocalReminderThatTheChangeRetired() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        try f.store.write { db in _ = try ReminderMutations.set(refs[0], dueAt: ten, condition: .always, in: db) }
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        _ = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        let (kMark, k10) = (try key(f, marker), try key(f, snooze10))
        let m1 = try f.server("m1")
        #expect(m1 == [kMark, k10, "UNREAD"])
        #expect(try f.inbox().isEmpty)
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten))
        // The scheduler keeps it: not read as moved to the Inbox elsewhere, and it wakes at 10:00
        let early = try f.store.dueItems(account: f.account, now: nine)
        #expect(early.snoozesWokenByMail.isEmpty && early.snoozesToWake.isEmpty)
        let due = try f.store.dueItems(account: f.account, now: ten)
        #expect(due.snoozesWokenByMail.isEmpty)
        #expect(due.snoozesToWake.map(\.0.gmailThreadID) == [refs[0].gmailThreadID])
    }

    // MARK: Changes made since

    @Test func aMoveBackToTheInboxElsewhereIsKept() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: []),
                      .fixture("m2", thread: "t2", minutes: 2, labels: [])])
        let refs = try ["t1", "t2"].map { try f.ref($0) }
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let (kMark, k9) = (try key(f, marker), try key(f, snooze9))
        // Gmail on the phone adds INBOX and leaves our labels; this app on the phone also removes them
        try remote(f, "m1", add: ["INBOX"], remove: [])
        try remote(f, "m2", add: ["INBOX"], remove: [kMark, k9])

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        #expect(undone.operationIDs.count == 1)
        try f.drain()
        let (m1, m2) = (try f.server("m1"), try f.server("m2"))
        #expect(m1 == ["INBOX"] && m2 == ["INBOX"])
        let inbox = Set(try f.inbox())
        #expect(inbox == ["t1", "t2"])
    }

    @Test func aNewerReminderSetElsewhereIsKept() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        try f.labels([("L_s10", snooze10)])
        let kMark = try key(f, marker)
        try remote(f, "m1", add: ["L_s10"], remove: [try key(f, snooze9)])

        let undone = try f.store.undo(receipt, origin: .app)
        #expect(undone == nil)
        let m1 = try f.effective("m1")
        #expect(m1 == [kMark, "L_s10", "UNREAD"])
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten))
    }

    @Test func undoAfterTheWakeChangesNothing() throws {
        let f = try MutationFixture()
        try f.setting(markUnread: true)
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: [])])
        let refs = [try f.ref("t1")]
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        _ = try f.store.apply(.unsnooze(refs), origin: .app)
        try f.drain()
        let woken = try f.server("m1")
        #expect(woken == ["INBOX", "UNREAD"])

        let undone = try f.store.undo(receipt, origin: .app)
        #expect(undone == nil)
        let m1 = try f.effective("m1")
        #expect(m1 == ["INBOX", "UNREAD"])
        let inbox = try f.inbox()
        #expect(inbox == ["t1"])
    }

    @Test func aMessageThatArrivedAfterTheReminderIsUntouched() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"])])
        let refs = [try f.ref("t1")]
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        try f.upsert([.fixture("m2", thread: "t1", minutes: 5, labels: ["INBOX", "UNREAD"], history: 5)])

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        for id in undone.operationIDs {
            guard case let .modifyLabels(ids, _, _, _) = try f.op(id).payload else { continue }
            #expect(ids == [GmailMessageID("m1")])
        }
        try f.drain()
        let (m1, m2) = (try f.server("m1"), try f.server("m2"))
        #expect(m1 == ["INBOX"] && m2 == ["INBOX", "UNREAD"])
    }

    // MARK: Ops and accounts

    @Test func undoWhileTheOpIsInFlightRestoresOnceItLands() throws {
        let f = try MutationFixture()
        try f.labels([("L_mark", marker), ("L_s9", snooze9)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"])])
        let refs = [try f.ref("t1")]
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        let claimed = try f.claim()
        #expect(claimed.map(\.id) == receipt.operationIDs)

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        #expect(undone.operationIDs.count == 1)
        let payload = try f.op(undone.operationIDs[0]).payload
        #expect(payload == .modifyLabels(ids: [GmailMessageID("m1")], add: [GmailLabelID("INBOX")],
                                         remove: [GmailLabelID("L_mark"), GmailLabelID("L_s9")], addNames: []))
        for op in claimed { try f.store.complete(op.id, outcome: .labelsApplied) }
        try f.drain()
        let m1 = try f.server("m1")
        #expect(m1 == ["INBOX"])
        let inbox = try f.inbox()
        #expect(inbox == ["t1"])
    }

    @Test func aBatchAcrossTwoAccountsUndoesEachAccount() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"])])
        let other = try f.store.addAccount(email: "other@example.com", displayName: nil, scopes: [])
        try f.store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: other, removeMissing: false)
        try f.store.upsertLabels([LabelUpsert(gmailLabelID: GmailLabelID("O_mark"), name: marker, type: "user"),
                                  LabelUpsert(gmailLabelID: GmailLabelID("O_s9"), name: snooze9, type: "user")],
                                 account: other, removeMissing: false)
        _ = try f.store.upsertMessages([.fixture("o1", thread: "o-t1", labels: ["UNREAD"])], account: other, generation: 1)
        let otherRef = try #require(try f.store.thread(account: other, gmailThreadID: GmailThreadID("o-t1")))
        let refs = [try f.ref("t1"), otherRef]
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        guard case let .modifyMessages(edits)? = receipt.exactUndo else { Issue.record("exact undo"); return }
        #expect(Set(edits.map(\.account)) == [f.account, other])
        try f.drain()
        let otherOps = try f.store.claimReadyOperations(account: other, now: Date().addingTimeInterval(1), limit: 50,
                                                        ownerID: "test-owner")
        for op in otherOps { try f.store.complete(op.id, outcome: .labelsApplied) }
        let o1Snoozed = try f.store.read { db in
            try String.fetchOne(db, sql: "SELECT server_label_ids FROM messages WHERE gmail_message_id = 'o1'")
        }
        #expect(Set(Labels.split(o1Snoozed ?? "")) == ["O_mark", "O_s9", "UNREAD"])

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        let accounts = try Set(undone.operationIDs.map { try f.op($0).accountID })
        #expect(accounts == [f.account, other])
        let unread = try addsUnread(f, undone.operationIDs)
        #expect(!unread)
        try f.drain()
        let moreOps = try f.store.claimReadyOperations(account: other, now: Date().addingTimeInterval(1), limit: 50,
                                                       ownerID: "test-owner")
        for op in moreOps { try f.store.complete(op.id, outcome: .labelsApplied) }
        let m1 = try f.server("m1")
        #expect(m1 == ["INBOX"])
        let o1 = try f.store.read { db in
            try String.fetchOne(db, sql: "SELECT server_label_ids FROM messages WHERE gmail_message_id = 'o1'")
        }
        #expect(Set(Labels.split(o1 ?? "")) == ["UNREAD"])
    }

    @Test func aTokenWithLabelsOutsideTheReminderFamilyIsRefused() throws {
        let (f, refs) = try mixedFixture()
        let crafted = ActionReceipt(operationIDs: [], undo: .unsnooze(refs), exactUndo: .modifyMessages([
            MessageLabelEdit(account: f.account, ids: [GmailMessageID("m1")], add: [GmailLabelID("TRASH")],
                             remove: [GmailLabelID(marker)]),
        ]))
        let undone = try f.store.undo(crafted, origin: .app)
        #expect(undone == nil)
        let open = try f.ops([.pending])
        #expect(open.isEmpty)
    }

    // MARK: Trash, spam and the Inbox

    @Test func undoLeavesMailTrashedOrSpammedSinceAlone() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX"]),
                      .fixture("m3", thread: "t3", minutes: 3, labels: ["INBOX"])])
        let refs = try ["t1", "t2", "t3"].map { try f.ref($0) }
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let (kMark, k9) = (try key(f, marker), try key(f, snooze9))
        try remote(f, "m1", add: ["TRASH"], remove: [])
        try remote(f, "m2", add: ["SPAM"], remove: [])

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        for id in undone.operationIDs {
            guard case let .modifyLabels(ids, _, _, _) = try f.op(id).payload else { continue }
            #expect(ids == [GmailMessageID("m3")])
        }
        try f.drain()
        let (m1, m2, m3) = (try f.server("m1"), try f.server("m2"), try f.server("m3"))
        #expect(m1 == ["TRASH", kMark, k9])
        #expect(m2 == ["SPAM", kMark, k9])
        #expect(m3 == ["INBOX"])
    }

    @Test func redoAfterAMoveToTheInboxElsewhereKeepsTheMove() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: [])])
        let refs = [try f.ref("t1")]
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let undone = try #require(try f.store.undo(receipt, origin: .app))
        try f.drain()
        try remote(f, "m1", add: ["INBOX"], remove: [])

        let redone = try f.store.undo(undone, origin: .app)
        #expect(redone == nil)
        let open = try f.ops([.pending])
        #expect(open.isEmpty)
        let m1 = try f.effective("m1")
        #expect(m1 == ["INBOX"])
        let snooze = try f.snoozeRow("t1")
        #expect(snooze == nil)
        let inbox = try f.inbox()
        #expect(inbox == ["t1"])
    }

    @Test func undoOfARescheduleAfterAMoveToTheInboxElsewhereAddsNoReminder() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: [])])
        let refs = [try f.ref("t1")]
        _ = try f.store.apply(.snooze(refs, until: ten), origin: .app)
        try f.drain()
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let (kMark, k9) = (try key(f, marker), try key(f, snooze9))
        // Gmail on the phone adds INBOX and leaves our labels
        try remote(f, "m1", add: ["INBOX"], remove: [])

        let undone = try f.store.undo(receipt, origin: .app)
        #expect(undone == nil)
        let m1 = try f.effective("m1")
        #expect(m1 == ["INBOX", kMark, k9])
        let stampAt10 = try f.raw("SELECT key FROM labels WHERE name = ?", [snooze10]).first
        let k10: String? = stampAt10?["key"]
        #expect(k10.map { !m1.contains($0) } ?? true)
    }

    // MARK: Another device

    /// The second Mac or the phone sees another device's snooze and then its undo only through Gmail history.
    @Test func anUndoSyncedFromAnotherDeviceDoesNotMoveTheThreadUp() throws {
        let f = try MutationFixture()
        let future = "OpenHuman/Reminder/20991012T0900Z"
        try f.labels([("L_mark", marker), ("L_future", future), ("L_s9", snooze9)])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX"]),
                      .fixture("m3", thread: "t3", minutes: 3, labels: ["INBOX"])])
        let before = try f.inbox()
        #expect(before == ["t3", "t2", "t1"])

        try remote(f, "m1", add: ["L_mark", "L_future"], remove: ["INBOX"])
        let snoozed = try f.inbox()
        #expect(snoozed == ["t3", "t2"])
        try remote(f, "m1", add: ["INBOX"], remove: ["L_mark", "L_future"])
        let after = try f.inbox()
        #expect(after == before, "an undo is not a wake")
        let boost: Int64? = try f.threadRow("t1")["sort_boost_at"]
        #expect(boost == nil)

        // A reminder that was due and disappears is still a wake: the thread comes back on top
        try remote(f, "m2", add: ["L_mark", "L_s9"], remove: ["INBOX"])
        try remote(f, "m2", add: ["INBOX"], remove: ["L_mark", "L_s9"])
        let woken = try f.inbox()
        #expect(woken == ["t2", "t3", "t1"])
    }

    // MARK: Echo path

    /// The other device's change arrives after Gmail has echoed ours through history, with the op links still in place.
    @Test func aNewerReminderAfterTheEchoIsKept() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let receipt = try f.store.apply(.snooze(refs, until: nine), origin: .app)
        try f.drain()
        let (kMark, k9) = (try key(f, marker), try key(f, snooze9))
        try f.labels([("L_s10", snooze10)])
        _ = try f.store.applyLabelDeltas([LabelDelta(gmailMessageID: GmailMessageID("m1"), historyID: HistoryID(1_000_000),
                                                     added: [GmailLabelID(kMark), GmailLabelID(k9)],
                                                     removed: [GmailLabelID("INBOX")], fullSetIfKnown: nil)],
                                         account: f.account)
        _ = try f.store.applyLabelDeltas([LabelDelta(gmailMessageID: GmailMessageID("m1"), historyID: HistoryID(1_000_001),
                                                     added: [GmailLabelID("L_s10")], removed: [GmailLabelID(k9)],
                                                     fullSetIfKnown: nil)],
                                         account: f.account)

        let undone = try f.store.undo(receipt, origin: .app)
        #expect(undone == nil)
        let m1 = try f.effective("m1")
        #expect(m1 == [kMark, "L_s10", "UNREAD"])
        let wake: Int64? = try f.snoozeRow("t1")?["wake_at"]
        #expect(wake == epochMillis(ten))
    }
}
