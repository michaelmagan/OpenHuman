import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Synchronization
import Testing
@testable import OpenHumanStore

@Suite struct SearchHitBatchTests {
    @Test func batchedHitsEqualPerHitHits() throws {
        let store = try MailStore.openInMemoryForTesting()
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let firstAccount = try #require(corpus.accounts.first)

        let queries: [(String, [AccountID]?)] = [
            ("invoice", nil),
            ("from:user0@example.com", [firstAccount]),
            ("has:attachment", nil),
            ("no-such-synthetic-term", nil),
        ]
        for (text, accounts) in queries {
            let page = try comparePage(in: store, text: text, accounts: accounts)
            #expect(page.hits.isEmpty == (text == "no-such-synthetic-term"), "\(text)")
        }

        let rankings: [any SearchRanking] = [BM25RecencyRanking(), NewestFirstSearchRanking()]
        for ranking in rankings {
            let first = try comparePage(in: store, text: "invoice", limit: 7, ranking: ranking)
            let cursor = try #require(first.nextCursor)
            let second = try comparePage(in: store, text: "invoice", after: cursor, limit: 7, ranking: ranking)
            #expect(second.hits.count == 7)
            #expect(Set(first.hits.map(\.thread.id)).isDisjoint(with: second.hits.map(\.thread.id)))
        }
    }

    @Test func batchedHybridHitsPreserveDecorationsAndMatchDetails() throws {
        let fixture = try SearchFixture()
        let store = fixture.store
        let news = try #require(try store.thread(account: fixture.account, gmailThreadID: GmailThreadID("t-news")))
        let firedAt = searchTestNow.addingTimeInterval(86_400)
        _ = try store.write { db in try ReminderMutations.set(news, dueAt: firedAt, condition: .always, in: db) }
        let reminder = try #require(try store.activeReminders(account: fixture.account, limit: 1).first)
        let receipt = try #require(try store.fireReminder(reminder.reminder.id, now: firedAt, satisfied: false))
        try #require(!receipt.operationIDs.isEmpty)

        let candidates = try ["news", "inv1"].enumerated().map { index, id in
            let gmailID = GmailMessageID(id)
            let message = try #require(try store.message(account: fixture.account, gmailMessageID: gmailID))
            return ExternalSearchCandidate(message: message.id, gmailMessageID: gmailID, score: 1 / Double(index + 1))
        }
        let external = ExternalSearchCandidates(source: .semantic, candidates: candidates)
        let ranking = BlendedSearchRanking()
        let page = try comparePage(in: store, text: "invoice", external: external, ranking: ranking)
        let semantic = try #require(page.hits.first { $0.thread.id == news.rowID })
        #expect(semantic.thread.hasPendingChanges)
        #expect(semantic.thread.categoryLabelIDs.count == 1)
        #expect(semantic.thread.returnedByReminder)
        #expect(semantic.sources == [.semantic])
        #expect(semantic.bestMessageID == candidates[0].message)
        #expect(semantic.highlight == nil)
        #expect(semantic.scoreBreakdown != nil)

        let fused = try #require(page.hits.first { $0.sources == [.lexical, .semantic] })
        #expect(fused.highlight?.contains("\u{02}invoice\u{03}") == true)
        #expect(fused.bestMessageID != nil)
        #expect(fused.scoreBreakdown != nil)

        let first = try comparePage(in: store, text: "invoice", limit: 1, external: external, ranking: ranking)
        let cursor = try #require(first.nextCursor)
        let rest = try comparePage(in: store, text: "invoice", after: cursor, external: external, ranking: ranking)
        #expect(first.hits + rest.hits == page.hits)
    }

    @Test func statementCountIsBounded() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let messages = (0..<60).map {
            MessageUpsert.fixture("batch-\($0)", minutes: $0, labels: ["INBOX", "CATEGORY_PROMOTIONS"],
                                  subject: "Quarterly invoice")
        }
        _ = try store.upsertMessages(messages, account: account, generation: 1)

        for (text, expectedHighlights) in [("invoice", 50), ("in:inbox", 0)] {
            let query = try parseSearchQuery(text)
            let (page, statements) = try store.read { db in
                let traced = Mutex<[String]>([])
                db.trace(options: .statement) { event in
                    // SQLite prefixes statements run inside FTS5 with "--".
                    if case let .statement(statement) = event, !statement.sql.hasPrefix("--") {
                        traced.withLock { $0.append(statement.sql) }
                    }
                }
                defer { db.trace(options: [], nil) }
                let page = try MailStore.searchPage(query, accounts: [account], after: nil, limit: 50,
                                                    ranking: BM25RecencyRanking(), now: searchTestNow, in: db)
                return (page, traced.withLock { $0 })
            }
            #expect(page.hits.count == 50, "\(text)")
            #expect(page.nextCursor != nil, "\(text)")
            #expect(page.hits.filter { $0.highlight != nil }.count == expectedHighlights, "\(text)")
            #expect(statements.count <= 10 + expectedHighlights, "\(text) ran \(statements.count) statements")

            let threadRead = try #require(statements.first { $0.contains("FROM threads t WHERE t.tid IN") })
            let plan = try queryPlan(store, threadRead, ["[1,2]"])
            #expect(plan.contains("SEARCH t USING INTEGER PRIMARY KEY"), "\(plan)")
            #expect(!plan.contains("TEMP B-TREE"), "\(plan)")
        }
    }

    @Test func hitsKeepRankOrder() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let messages = (0..<4).map { MessageUpsert.fixture("rank-\($0)", minutes: $0, subject: "Quarterly invoice") }
        _ = try store.upsertMessages(messages, account: account, generation: 1)
        let expected = try [2, 0, 3, 1].map { index in
            let ref = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t-rank-\(index)")))
            return ref.rowID
        }
        let scores = Dictionary(uniqueKeysWithValues: expected.enumerated().map { ($0.element, -Double($0.offset)) })
        let ranking = FixedRanking(scoresByThread: scores)
        let first = try comparePage(in: store, text: "invoice", limit: 2, ranking: ranking)
        let cursor = try #require(first.nextCursor)
        let second = try comparePage(in: store, text: "invoice", after: cursor, limit: 2, ranking: ranking)
        #expect(first.hits.map(\.thread.id) == Array(expected.prefix(2)))
        #expect(second.hits.map(\.thread.id) == Array(expected.suffix(2)))
        #expect(second.nextCursor == nil)
    }

    private struct FixedRanking: SearchRanking {
        let scoresByThread: [ThreadRowID: Double]

        func scores(for candidates: [SearchCandidate], query: SearchQuery, now: Date) -> [Double] {
            candidates.map { scoresByThread[$0.threadID, default: 0] }
        }
    }

    private func comparePage(in store: MailStore, text: String, accounts: [AccountID]? = nil, after: ThreadCursor? = nil,
                             limit: Int = 50, external: ExternalSearchCandidates? = nil,
                             ranking: any SearchRanking = BM25RecencyRanking()) throws -> SearchPage {
        let query = try parseSearchQuery(text)
        let actual = try store.search(query, accounts: accounts, after: after, limit: limit, external: external,
                                      ranking: ranking, now: searchTestNow)
        let reference = try store.read { db in
            try MailStore.searchPage(query, accounts: accounts, after: after, limit: limit, ranking: ranking,
                                     now: searchTestNow, external: external, in: db) { tids, db in
                var items: [Int64: ThreadListItem] = [:]
                for tid in tids {
                    items[tid] = try MailStore.threadItem(tid: tid, in: db)
                }
                return items
            }
        }
        #expect(actual == reference, "\(text)")
        return actual
    }
}
