import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct ListPendingSetTests {
    @Test func pendingFlagMatchesCorrelatedSubquery() throws {
        let store = try MailStore.openInMemoryForTesting()
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let account = try #require(corpus.accounts.first)
        let inbox = MailboxView.system(account, .inbox)
        let allMail = MailboxView.system(account, .allMail)
        let statuses: [OperationStatus] = [.pending, .inFlight, .succeeded, .failed, .cancelled]
        let inboxItems = try store.threadPage(view: inbox, after: nil, limit: statuses.count).items
        try #require(inboxItems.count == statuses.count)

        for (item, status) in zip(inboxItems, statuses) {
            let receipt = try store.apply(.archive([item.ref]), origin: .app)
            let id = try #require(receipt.operationIDs.first)
            try store.write { db in
                try db.execute(sql: "UPDATE pending_operations SET status = ? WHERE op_id = ?",
                               arguments: [status.rawValue, id.rawValue])
            }
        }

        let upsert = try store.upsertMessages([
            .fixture("pending-inbox-1", thread: "pending-inbox", minutes: 1),
            .fixture("pending-inbox-2", thread: "pending-inbox", minutes: 2),
        ], account: account, generation: 1)
        let inboxID = try firstTid(upsert)
        let inboxRef = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("pending-inbox")))
        let receipt = try store.apply(.markUnread([inboxRef]), origin: .app)
        try #require(receipt.operationIDs.count == 1)

        var expected: [(MailboxView, Set<ThreadRowID>)] = [
            (inbox, [inboxID]),
            (allMail, Set(inboxItems.prefix(2).map(\.id) + [inboxID])),
        ]
        expected += corpus.accounts.dropFirst().map { (.system($0, .allMail), []) }

        for (view, pendingIDs) in expected {
            var cursor: ThreadCursor?
            var flagged = Set<ThreadRowID>()
            repeat {
                let page = try store.threadPage(view: view, after: cursor, limit: 7)
                for item in page.items {
                    let single = try #require(try store.thread(item.ref))
                    #expect(item.hasPendingChanges == single.hasPendingChanges)
                    if item.hasPendingChanges { flagged.insert(item.id) }
                }
                cursor = page.nextCursor
            } while cursor != nil
            #expect(flagged == pendingIDs)

            let window = try store.read { try MailStore.window(view: view, limit: 2000, in: $0) }
            #expect(Set(window.items.filter(\.hasPendingChanges).map(\.id)) == pendingIDs)
            if view == allMail {
                #expect(Set(inboxItems.map(\.id)).isSubset(of: Set(window.items.map(\.id))))
            }
        }
    }

    @Test func participantsMemoIsTransparent() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let view = MailboxView.system(account, .inbox)
        _ = try store.upsertMessages([
            .fixture("memo-initial", thread: "memo-thread", labels: ["INBOX", "UNREAD"],
                     from: "memo-initial@example.com", fromName: "Initial Sender"),
        ], account: account, generation: 1)

        ParticipantsMemo.shared.removeAll()
        let cold = try store.threadPage(view: view, after: nil, limit: 10)
        let warm = try store.threadPage(view: view, after: nil, limit: 10)
        #expect(cold == warm)
        let initial = try #require(cold.items.first)
        #expect(initial.participants.contains(
            ParticipantSummary(name: "Initial Sender", email: "memo-initial@example.com", isMe: false, hasUnread: true)
        ))

        _ = try store.upsertMessages([
            .fixture("memo-new", thread: "memo-thread", minutes: 1,
                     from: "memo-new@example.com", fromName: "New Sender", history: 2),
        ], account: account, generation: 1)
        let changed = try #require(try store.threadPage(view: view, after: nil, limit: 10).items.first)
        #expect(changed.id == initial.id)
        #expect(changed.participants != initial.participants)
        #expect(changed.participants.contains(
            ParticipantSummary(name: "New Sender", email: "memo-new@example.com", isMe: false, hasUnread: false)
        ))
    }

    @Test func memoStaysBounded() {
        let memo = ParticipantsMemo()
        let decoder = JSONDecoder()
        func json(_ index: Int) -> String {
            """
            [{"e":"memo-\(index)@example.com","me":0,"u":0}]
            """
        }

        #expect(memo.people("[]", decoder: decoder).isEmpty)
        #expect(memo.count == 0)
        for index in 0..<ParticipantsMemo.limit {
            _ = memo.people(json(index), decoder: decoder)
        }
        #expect(memo.count == ParticipantsMemo.limit)
        let first = memo.people(json(0), decoder: decoder)
        #expect(first.first?.email == "memo-0@example.com")
        #expect(memo.count == ParticipantsMemo.limit)

        for index in ParticipantsMemo.limit..<(ParticipantsMemo.limit + 10) {
            _ = memo.people(json(index), decoder: decoder)
            #expect(memo.count <= ParticipantsMemo.limit)
        }
        #expect(memo.count == 10)
        #expect(memo.people(json(0), decoder: decoder) == first)
        #expect(memo.count == 11)
        #expect(memo.people("invalid JSON", decoder: decoder).isEmpty)
    }

    @Test func memoPreservesParticipantNameBytes() {
        let memo = ParticipantsMemo()
        let decoder = JSONDecoder()
        let composed = "Caf\u{00E9}"
        let decomposed = "Cafe\u{0301}"
        func people(named name: String) -> [ParticipantSummary] {
            memo.people("""
                [{"n":"\(name)","e":"memo@example.com","me":0,"u":0}]
                """, decoder: decoder)
        }

        #expect(people(named: composed).first?.name.map { Array($0.utf8) } == Array(composed.utf8))
        #expect(people(named: decomposed).first?.name.map { Array($0.utf8) } == Array(decomposed.utf8))
    }

    @Test func detailLabelsKeepOrder() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let keys = ["Label_A", "Label_B", "Label_C"]
        try store.upsertLabels(keys.map { LabelUpsert(gmailLabelID: GmailLabelID($0), name: $0, type: "user") },
                               account: account, removeMissing: false)
        let result = try store.upsertMessages([.fixture("ordered-labels", labels: ["INBOX"] + keys)],
                                              account: account, generation: 1)
        let detail = try detailOf(store, result)
        let expected = Array(detail.labels.reversed())
        try #require(expected.count == 3)
        #expect(detail.labels.map(\.id) == detail.thread.userLabelIDs)

        // Stored IDs need not be in row order, and a missing ID should be ignored.
        let ids = [expected[0].id, LabelRowID(rawValue: -1), expected[1].id, expected[2].id, expected[0].id]
        try store.write { db in
            try db.execute(sql: "UPDATE threads SET user_label_rids = ? WHERE tid = ?",
                           arguments: [ids.map { String($0.rawValue) }.joined(separator: ","), detail.thread.id.rawValue])
        }
        let reordered = try detailOf(store, detail.thread.id)
        #expect(reordered.thread.userLabelIDs == ids)
        #expect(reordered.labels == expected + [expected[0]])
    }

    @Test func pageColumnsUsePrimaryKeyWithoutTempBTree() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([.fixture("query-plan")], account: account, generation: 1)
        let plan = try store.read { db -> String in
            let rid = try #require(try MailStore.resolve(.system(account, .inbox), in: db)).rid
            let rows = try Row.fetchAll(db, sql: """
                EXPLAIN QUERY PLAN
                SELECT \(MailStore.pageColumns), tl.sort_at, tl.unread
                FROM thread_labels AS tl JOIN threads AS t ON t.tid = tl.tid
                WHERE tl.label_rid = ? AND (tl.sort_at, tl.tid) < (?, ?)
                ORDER BY tl.sort_at DESC, tl.tid DESC LIMIT 51
                """, arguments: [rid, 9_999_999_999_999, 99])
            return rows.map { $0["detail"] as String }.joined(separator: "\n")
        }
        #expect(plan.contains("SEARCH tl USING PRIMARY KEY"), "\(plan)")
        #expect(plan.contains("SEARCH t USING INTEGER PRIMARY KEY"), "\(plan)")
        #expect(!plan.contains("TEMP B-TREE"), "\(plan)")
        #expect(!plan.contains("CORRELATED"), "\(plan)")
    }
}
