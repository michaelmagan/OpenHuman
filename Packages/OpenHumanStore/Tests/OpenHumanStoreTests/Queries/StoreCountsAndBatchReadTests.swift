import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Synchronization
import Testing
@testable import OpenHumanStore

private func traceStatements(_ store: MailStore, _ body: () throws -> Void) throws -> [String] {
    let seen = Mutex<[String]>([])
    try store.writeOutsideTransaction { db in
        db.trace(options: .statement) { event in
            if case let .statement(statement) = event, !statement.sql.hasPrefix("--") {
                seen.withLock { $0.append(statement.sql) }
            }
        }
    }
    defer { _ = try? store.writeOutsideTransaction { db in db.trace(options: [], nil) } }
    try body()
    return seen.withLock { $0 }
        .filter { !$0.hasPrefix("BEGIN") && !$0.hasPrefix("COMMIT") && !$0.hasPrefix("ROLLBACK")
            && !$0.hasPrefix("SAVEPOINT") && !$0.hasPrefix("RELEASE") && !$0.hasPrefix("PRAGMA") }
}

private func explainPlan(_ store: MailStore, _ sql: String) throws -> String {
    try store.read { db in
        let statement = try db.makeStatement(sql: "EXPLAIN QUERY PLAN " + sql)
        statement.setUncheckedArguments(StatementArguments(Array(repeating: 1, count: 40)))
        return try Row.fetchAll(statement).map { $0["detail"] as String }.joined(separator: "\n")
    }
}

@Suite struct StoreCountsAndBatchReadTests {
    @Test func importanceCountsMatchReferenceAcrossCategoriesAndEdgeCases() throws {
        let store = try MailStore.openInMemoryForTesting()
        let empty = try store.addAccount(email: "empty@example.com", displayName: "Empty", scopes: ["gmail.readonly"])
        #expect(try store.importanceCounts(account: empty)
                == ImportanceCounts(accountID: empty, important: 0, importantUnread: 0, normal: 0, suppressed: 0))
        #expect(try store.importanceCounts(account: AccountID(9999))
                == ImportanceCounts(accountID: AccountID(9999), important: 0, importantUnread: 0, normal: 0, suppressed: 0))

        let first = try store.addAccount(email: "first@example.com", displayName: "First", scopes: ["gmail.readonly"])
        let second = try store.addAccount(email: "second@example.com", displayName: "Second", scopes: ["gmail.readonly"])
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: first, removeMissing: false)
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: second, removeMissing: false)

        _ = try store.addImportanceRule(ImportanceRuleDefinition(
            accountID: first, kind: .sender, value: "muted@example.com", effect: .neverImportant
        ))
        _ = try store.upsertMessages([
            .fixture("f-imp-unread", thread: "t-f-1", minutes: 1, labels: ["INBOX", "IMPORTANT", "UNREAD"], from: "vip@example.com"),
            .fixture("f-imp-read", thread: "t-f-2", minutes: 2, labels: ["INBOX", "IMPORTANT"], from: "vip2@example.com"),
            .fixture("f-norm-unread", thread: "t-f-3", minutes: 3, labels: ["INBOX", "UNREAD"], from: "norm@example.com"),
            .fixture("f-norm-read", thread: "t-f-4", minutes: 4, labels: ["INBOX"], from: "norm2@example.com"),
            .fixture("f-sup-unread", thread: "t-f-5", minutes: 5, labels: ["INBOX", "IMPORTANT", "UNREAD"], from: "muted@example.com"),
            .fixture("f-archived", thread: "t-f-6", minutes: 6, labels: ["IMPORTANT", "UNREAD"], from: "arch@example.com"),
            .fixture("f-trash", thread: "t-f-7", minutes: 7, labels: ["INBOX", "TRASH", "IMPORTANT", "UNREAD"], from: "trash@example.com"),
            .fixture("f-spam", thread: "t-f-8", minutes: 8, labels: ["INBOX", "SPAM", "IMPORTANT", "UNREAD"], from: "spam@example.com"),
            .fixture("f-draft", thread: "t-f-9", minutes: 9, labels: ["INBOX", "DRAFT", "IMPORTANT", "UNREAD"], from: "first@example.com"),
            .fixture("f-snoozed", thread: "t-f-10", minutes: 10, labels: ["INBOX", "IMPORTANT", "UNREAD"], from: "snz@example.com"),
        ], account: first, generation: 1)

        let snoozeRef = try #require(try store.thread(account: first, gmailThreadID: GmailThreadID("t-f-10")))
        _ = try store.apply(.snooze([snoozeRef], until: Date(timeIntervalSince1970: 1_900_000_000)), origin: .app)

        _ = try store.upsertMessages([
            .fixture("s-imp-read", thread: "t-s-1", minutes: 1, labels: ["INBOX", "IMPORTANT"], from: "boss@example.com"),
            .fixture("s-norm-read", thread: "t-s-2", minutes: 2, labels: ["INBOX"], from: "peer@example.com"),
        ], account: second, generation: 1)

        for account in [empty, first, second] {
            let actual = try store.importanceCounts(account: account)
            let reference = try store.read { db -> ImportanceCounts in
                var expected = ImportanceCounts(accountID: account, important: 0, importantUnread: 0, normal: 0, suppressed: 0)
                for row in try Row.fetchAll(db, sql: """
                    SELECT importance, count(*) AS n, sum(unread_count > 0) AS u
                    FROM threads NOT INDEXED
                    WHERE account_id = ? AND in_inbox = 1
                    GROUP BY importance
                    """, arguments: [account.rawValue]) {
                    let n: Int = row["n"], u: Int = row["u"]
                    switch ThreadImportance(rawValue: row["importance"]) {
                    case .important: expected.important = n; expected.importantUnread = u
                    case .normal: expected.normal = n
                    case .suppressed: expected.suppressed = n
                    case nil: break
                    }
                }
                return expected
            }
            #expect(actual == reference, "account \(account.rawValue)")
        }
        let firstCounts = try store.importanceCounts(account: first)
        #expect(firstCounts.important == 2)
        #expect(firstCounts.importantUnread == 1)
        #expect(firstCounts.normal == 2)
        #expect(firstCounts.suppressed == 1)
    }

    @Test func mailboxCountsAndSyncStatusMatchReferenceAcrossAllStates() throws {
        let store = try MailStore.openInMemoryForTesting()
        let empty = try store.addAccount(email: "empty@example.com", displayName: nil, scopes: [])
        let emptyCounts = try store.counts(account: empty)
        #expect(emptyCounts.inboxUnread == 0)
        #expect(emptyCounts.draftsCount == 0)
        #expect(emptyCounts.pendingReviewCount == 0)
        #expect(emptyCounts.failedOperationCount == 0)

        let first = try store.addAccount(email: "a1@example.com", displayName: nil, scopes: [])
        let second = try store.addAccount(email: "a2@example.com", displayName: nil, scopes: [])
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: first, removeMissing: false)
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: second, removeMissing: false)

        let enabledSplit = try store.upsertSplit(account: first, id: nil, name: "News", ruleText: "from:@news.example",
                                                 position: 10, enabled: true)
        let disabledSplit = try store.upsertSplit(account: first, id: nil, name: "Paused", ruleText: "from:@paused.example",
                                                  position: 11, enabled: false)

        _ = try store.upsertMessages([
            .fixture("m1", minutes: 1, labels: ["INBOX", "UNREAD"], from: "editor@news.example"),
            .fixture("m2", minutes: 2, labels: ["INBOX", "UNREAD"], from: "hello@paused.example"),
            .fixture("m3", minutes: 3, labels: ["INBOX"], from: "read@news.example"),
            .fixture("m4", minutes: 4, labels: ["TRASH", "UNREAD"], from: "gone@example.com"),
        ], account: first, generation: 1)
        _ = try store.upsertMessages([
            .fixture("s1", minutes: 1, labels: ["INBOX", "UNREAD"], from: "other@example.com"),
        ], account: second, generation: 1)

        // Seed every (state, review_state) combination on account 1 and a separate mix on account 2.
        let states = ["editing", "failed", "scheduled", "sending", "sent", "discarded"]
        let reviews = ["none", "pending", "approved", "rejected"]
        for state in states {
            for review in reviews {
                try store.insertDraft(account: first, state: state, review: review)
            }
        }
        try store.insertDraft(account: second, state: "editing", review: "pending")
        try store.insertDraft(account: second, state: "failed", review: "none")

        // Seed every operation status across both accounts.
        let statuses: [OperationStatus] = [.pending, .inFlight, .succeeded, .failed, .failed, .cancelled]
        try store.write { db in
            for (index, status) in statuses.enumerated() {
                try db.execute(sql: """
                    INSERT INTO pending_operations (account_id, kind, payload_json, status, created_at, updated_at)
                    VALUES (?, 'create_label', '{"name":"X"}', ?, ?, ?)
                    """, arguments: [first.rawValue, status.rawValue, 1000 + index, 1000 + index])
            }
            try db.execute(sql: """
                INSERT INTO pending_operations (account_id, kind, payload_json, status, created_at, updated_at)
                VALUES (?, 'create_label', '{"name":"Y"}', 'failed', 2000, 2000)
                """, arguments: [second.rawValue])
        }

        for account in [empty, first, second] {
            let actual = try store.counts(account: account)
            let reference = try store.read { db -> MailboxCounts in
                var byLabel: [LabelRowID: LabelCount] = [:]
                var inboxUnread = 0
                for r in try Row.fetchAll(db, sql: """
                    SELECT label_rid, key, total_threads, unread_threads FROM labels WHERE account_id = ?
                    """, arguments: [account.rawValue]) {
                    byLabel[LabelRowID(rawValue: r["label_rid"])] = LabelCount(total: r["total_threads"], unread: r["unread_threads"])
                    if (r["key"] as String) == "INBOX" { inboxUnread = r["unread_threads"] }
                }
                var splitUnread: [SplitID: Int] = [:]
                for r in try Row.fetchAll(db, sql: """
                    SELECT s.split_id, l.unread_threads FROM splits s JOIN labels l ON l.label_rid = s.label_rid
                    WHERE s.account_id = ? AND s.enabled = 1
                    """, arguments: [account.rawValue]) {
                    splitUnread[SplitID(r["split_id"] as String)] = r["unread_threads"]
                }
                let drafts = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM drafts NOT INDEXED WHERE account_id = ? AND state IN ('editing', 'failed')
                    """, arguments: [account.rawValue]) ?? 0
                let review = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM drafts NOT INDEXED
                    WHERE account_id = ? AND review_state = 'pending' AND state IN ('editing', 'failed', 'scheduled')
                    """, arguments: [account.rawValue]) ?? 0
                let failed = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM pending_operations NOT INDEXED WHERE account_id = ? AND status = 'failed'
                    """, arguments: [account.rawValue]) ?? 0
                return MailboxCounts(accountID: account, byLabel: byLabel, inboxUnread: inboxUnread, splitUnread: splitUnread,
                                     draftsCount: drafts, pendingReviewCount: review, failedOperationCount: failed)
            }
            #expect(actual == reference, "counts mismatch for account \(account.rawValue)")

            let status = try store.syncStatus(account: account)
            let expectedOps = try store.read { db in
                (pending: try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM pending_operations NOT INDEXED
                    WHERE account_id = ? AND status IN ('pending', 'in_flight')
                    """, arguments: [account.rawValue]) ?? 0,
                 failed: try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM pending_operations NOT INDEXED WHERE account_id = ? AND status = 'failed'
                    """, arguments: [account.rawValue]) ?? 0)
            }
            #expect(status.pendingOperations == expectedOps.pending)
            #expect(status.failedOperations == expectedOps.failed)
        }

        let firstCounts = try store.counts(account: first)
        #expect(firstCounts.splitUnread[enabledSplit] == 1)
        #expect(firstCounts.splitUnread[disabledSplit] == nil)
        #expect(firstCounts.draftsCount == 8)
        #expect(firstCounts.pendingReviewCount == 3)
        #expect(firstCounts.failedOperationCount == 2)
    }

    @Test func bodyCountsMatchReferenceAcrossAllBodyStates() throws {
        let store = try MailStore.openInMemoryForTesting()
        let empty = try store.addAccount(email: "empty@example.com", displayName: nil, scopes: [])
        #expect(try store.bodyCounts(account: empty) == BodyCounts(stored: 0, pending: 0, failed: 0))

        let corpus = try SyntheticCorpus.generate(.small, in: store)
        try store.write { db in
            try db.execute(sql: """
                UPDATE messages SET is_draft = mid % 2, in_spam = (mid / 2) % 2, in_trash = (mid / 4) % 2,
                                    body_state = mid % 4
                """)
        }
        for account in [empty] + corpus.accounts {
            let actual = try store.bodyCounts(account: account)
            let reference = try store.read { db -> BodyCounts in
                var expected = BodyCounts()
                for row in try Row.fetchAll(db, sql: """
                    SELECT body_state, COUNT(*) AS n FROM messages NOT INDEXED WHERE account_id = ? GROUP BY body_state
                    """, arguments: [account.rawValue]) {
                    let n: Int = row["n"]
                    switch row["body_state"] as Int {
                    case 2: expected.stored += n
                    case 3: expected.failed += n
                    default: expected.pending += n
                    }
                }
                return expected
            }
            #expect(actual == reference, "account \(account.rawValue)")
        }
    }

    @Test func countQueriesUseCoveringOrIndexedPlansAndMeetStatementBudgets() throws {
        let store = try MailStore.openInMemoryForTesting()
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let account = try #require(corpus.accounts.first)
        let otherAccount = try #require(corpus.accounts.last)
        try store.insertDraft(account: account, state: "editing", review: "pending")
        try store.insertDraft(account: account, state: "scheduled", review: "pending")
        for index in 0..<38 {
            try store.insertDraft(account: index < 18 ? account : otherAccount,
                                  state: index % 2 == 0 ? "sent" : "discarded", review: "none")
        }
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO pending_operations (account_id, kind, payload_json, status, created_at, updated_at)
                VALUES (?, 'create_label', '{"name":"Fail"}', 'failed', 1000, 1000)
                """, arguments: [account.rawValue])
        }

        let importanceStatements = try traceStatements(store) { _ = try store.importanceCounts(account: account) }
        #expect(importanceStatements.count == 1, "\(importanceStatements)")

        let mailboxStatements = try traceStatements(store) { _ = try store.counts(account: account) }
        #expect(mailboxStatements.count == 2, "\(mailboxStatements)")

        let bodyStatements = try traceStatements(store) { _ = try store.bodyCounts(account: account) }
        #expect(bodyStatements.count == 1, "\(bodyStatements)")

        let syncStatements = try traceStatements(store) { _ = try store.syncStatus(account: account) }
        // sync_lease + sync_state + single-pass pending_operations counts
        #expect(syncStatements.count <= 3, "\(syncStatements)")

        func verifyPlans(stage: String) throws {
            let importancePlan = try explainPlan(store, importanceStatements[0])
            #expect(importancePlan.contains("USING COVERING INDEX threads_inbox_importance"), "\(stage):\n\(importancePlan)")
            #expect(!importancePlan.contains("TEMP B-TREE"), "\(stage):\n\(importancePlan)")

            let draftOpsSQL = try #require(mailboxStatements.first { $0.contains("FROM drafts") })
            let draftOpsPlan = try explainPlan(store, draftOpsSQL)
            #expect(draftOpsPlan.contains("drafts_by_account"), "\(stage):\n\(draftOpsPlan)")
            #expect(draftOpsPlan.contains("USING COVERING INDEX pending_ops_ready"), "\(stage):\n\(draftOpsPlan)")
            #expect(!draftOpsPlan.contains("SCAN drafts"), "\(stage):\n\(draftOpsPlan)")
            #expect(!draftOpsPlan.contains("TEMP B-TREE"), "\(stage):\n\(draftOpsPlan)")

            let bodyPlan = try explainPlan(store, bodyStatements[0])
            #expect(bodyPlan.contains("USING COVERING INDEX messages_body_stored"), "\(stage):\n\(bodyPlan)")
            #expect(bodyPlan.contains("messages_need_body"), "\(stage):\n\(bodyPlan)")
            #expect(!bodyPlan.contains("SCAN messages"), "\(stage):\n\(bodyPlan)")
            #expect(!bodyPlan.contains("TEMP B-TREE"), "\(stage):\n\(bodyPlan)")

            let opsSQL = try #require(syncStatements.first { $0.contains("FROM pending_operations") })
            let opsPlan = try explainPlan(store, opsSQL)
            #expect(opsPlan.contains("USING COVERING INDEX pending_ops_ready"), "\(stage):\n\(opsPlan)")
            #expect(!opsPlan.contains("TEMP B-TREE"), "\(stage):\n\(opsPlan)")
        }

        try verifyPlans(stage: "fresh")
        try store.write { db in try db.execute(sql: "ANALYZE") }
        try verifyPlans(stage: "analyzed")
    }

    @Test func windowAndDetailAvoidRedundantLookups() throws {
        let store = try MailStore.openInMemoryForTesting()
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let account = try #require(corpus.accounts.first)

        let windowStatements = try traceStatements(store) {
            let window = try store.read { db in
                try MailStore.window(view: .system(account, .inbox), limit: 50, in: db)
            }
            #expect(!window.items.isEmpty)
            #expect(window.totalCount == window.items.count)
        }
        let resolveQueries = windowStatements.filter { $0.contains("FROM labels WHERE account_id = ? AND key = ?") }
        #expect(resolveQueries.count == 1, "window should resolve its view once:\n\(windowStatements)")
        #expect(!windowStatements.contains { $0.contains("SELECT total_threads FROM labels") }, "\(windowStatements)")
        #expect(!windowStatements.contains { $0.contains("sort_boost_at IS NOT NULL AND reminder_at IS NULL") },
                "unboosted window should skip ReminderReturns re-query:\n\(windowStatements)")

        let missingStatements = try traceStatements(store) {
            let window = try store.read { db in
                try MailStore.window(view: .label(account, GmailLabelID("Label_Missing")), limit: 50, in: db)
            }
            #expect(window == ThreadWindow(items: [], hasMore: false, totalCount: 0))
        }
        #expect(missingStatements.count == 1, "\(missingStatements)")

        let big = try #require(corpus.thirtyMessageThread)
        let ref = try #require(try store.thread(account: big.account, gmailThreadID: big.gmailThreadID))
        let detailStatements = try traceStatements(store) {
            let detail = try #require(try store.threadDetail(ref.rowID))
            #expect(detail.messages.count == 30)
        }
        let messageQueries = detailStatements.filter { $0.contains("FROM messages WHERE tid = ?") }
        #expect(messageQueries.count == 1, "threadDetail should query messages once:\n\(detailStatements)")
        #expect(!detailStatements.contains { $0.contains("sort_boost_at IS NOT NULL AND reminder_at IS NULL") },
                "unboosted threadDetail should skip ReminderReturns re-query:\n\(detailStatements)")
    }

    @Test func recentThreadsBatchesReadsAndMatchesPerItemReference() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        var messages: [MessageUpsert] = []
        for index in 0..<25 {
            if index % 2 == 0 {
                messages.append(.fixture("rec-\(index)", thread: "t-rec-\(index)", minutes: index,
                                         labels: ["INBOX", "CATEGORY_UPDATES"], from: "bob@example.com",
                                         fromName: "Bob", to: ["me@example.com"], subject: "From Bob \(index)"))
            } else {
                messages.append(.fixture("rec-\(index)", thread: "t-rec-\(index)", minutes: index,
                                         labels: ["SENT", "INBOX"], from: "me@example.com", fromName: "Me",
                                         to: ["bob@example.com"], subject: "To Bob \(index)"))
            }
        }
        _ = try store.upsertMessages(messages, account: account, generation: 1)

        // Add pending op on one thread and a returned reminder on another to exercise all decorations.
        let pendingRef = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t-rec-4")))
        _ = try store.apply(.markUnread([pendingRef]), origin: .app)
        let remindedRef = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t-rec-6")))
        let fireAt = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try store.write { db in try ReminderMutations.set(remindedRef, dueAt: fireAt, condition: .always, in: db) }
        let active = try #require(try store.activeReminders(account: account, limit: 1).first)
        _ = try store.fireReminder(active.reminder.id, now: fireAt, satisfied: false)

        var recent: [ThreadListItem] = []
        let statements = try traceStatements(store) {
            recent = try store.recentThreads(involving: "bob@example.com", account: account, limit: 25)
        }
        #expect(recent.count == 25)
        #expect(statements.count <= 8, "recentThreads ran \(statements.count) statements:\n\(statements)")

        let threadBatch = try #require(statements.first { $0.contains("FROM threads t WHERE t.tid IN") })
        let batchPlan = try explainPlan(store, threadBatch)
        #expect(batchPlan.contains("SEARCH t USING INTEGER PRIMARY KEY"), "\(batchPlan)")
        #expect(!batchPlan.contains("CORRELATED"), "\(batchPlan)")
        #expect(!batchPlan.contains("TEMP B-TREE"), "\(batchPlan)")

        let reference = try store.read { db in
            try recent.compactMap { try MailStore.threadItem(tid: $0.id.rawValue, in: db) }
        }
        #expect(recent == reference)
        #expect(recent.first { $0.id == pendingRef.rowID }?.hasPendingChanges == true)
        #expect(recent.first { $0.id == remindedRef.rowID }?.returnedByReminder == true)
        #expect(recent.first { $0.id == pendingRef.rowID }?.categoryLabelIDs.count == 1)
    }

    @Test func syncLookupsAndOperationClaimingAreBatched() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let messages = (0..<40).map { index in
            MessageUpsert.fixture("sync-\(index)", thread: "t-sync-\(index)", minutes: index,
                                  labels: ["INBOX"], history: UInt64(100 + index))
        }
        _ = try store.upsertMessages(messages, account: account, generation: 1)

        var stubs: [(GmailThreadID, HistoryID)] = []
        for index in 0..<40 {
            let requested = index % 2 == 0 ? UInt64(100 + index + 1) : UInt64(100 + index)
            stubs.append((GmailThreadID("t-sync-\(index)"), HistoryID(requested)))
        }
        // Include missing, duplicate, and quote-containing thread IDs.
        stubs.append((GmailThreadID("t-missing-1"), HistoryID(5)))
        stubs.append((GmailThreadID("t-sync-0"), HistoryID(200)))
        stubs.append((GmailThreadID("t-quote-\"x\"\\y"), HistoryID(1)))

        var needed: [GmailThreadID] = []
        let fetchStatements = try traceStatements(store) {
            needed = try store.threadsNeedingFetch(account: account, stubs: stubs)
        }
        #expect(fetchStatements.count == 1, "\(fetchStatements)")
        let fetchPlan = try explainPlan(store, fetchStatements[0])
        #expect(fetchPlan.contains("sqlite_autoindex_threads_1"), "\(fetchPlan)")
        #expect(!fetchPlan.contains("SCAN threads"), "\(fetchPlan)")

        let expectedNeeded = (0..<40).filter { $0 % 2 == 0 }.map { GmailThreadID("t-sync-\($0)") }
            + [GmailThreadID("t-missing-1"), GmailThreadID("t-sync-0"), GmailThreadID("t-quote-\"x\"\\y")]
        #expect(needed == expectedNeeded)

        let probeIDs = (0..<60).map { GmailMessageID("sync-\($0)") }
        var known: Set<GmailMessageID> = []
        let knownStatements = try traceStatements(store) {
            known = try store.knownMessageIDs(account: account, among: probeIDs)
        }
        #expect(knownStatements.count == 1, "\(knownStatements)")
        #expect(known == Set((0..<40).map { GmailMessageID("sync-\($0)") }))

        // Enqueue 25 independent pending operations and claim them all in one batch.
        for index in 0..<25 {
            let ref = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t-sync-\(index)")))
            _ = try store.apply(.star([ref]), origin: .app)
        }
        var claimed: [OperationItem] = []
        let claimStatements = try traceStatements(store) {
            claimed = try store.claimReadyOperations(account: account, now: Date(), limit: 25, ownerID: "worker-1")
        }
        #expect(claimed.count == 25)
        #expect(claimed.allSatisfy { $0.status == .inFlight })
        #expect(zip(claimed, claimed.dropFirst()).allSatisfy { $0.id.rawValue < $1.id.rawValue })
        #expect(claimStatements.count <= 10, "claimReadyOperations ran \(claimStatements.count) statements:\n\(claimStatements)")
    }

    @Test func superhumanRemindersDetailAndBatchListingPreserveSemantics() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        try store.setSetting(
            SettingKey(name: SuperhumanReminderRule.backlogKey, defaultValue: false, isSafetyKey: false),
            true, scope: .global
        )

        var batch: [MessageUpsert] = []
        for index in 0..<12 {
            batch.append(.fixture("orig-\(index)", thread: "t-sh-\(index)", minutes: index * 10,
                                  labels: ["INBOX"], from: "colleague@example.com", subject: "Follow up \(index)"))
            batch.append(.fixture("rem-\(index)", thread: "t-sh-\(index)", minutes: index * 10 + 5,
                                  labels: ["INBOX"], from: "reminder@superhuman.com", subject: "Reminder \(index)"))
        }
        batch.append(.fixture("local-rem-orig", thread: "t-local-rem", minutes: 0,
                              labels: ["INBOX"], from: "peer@example.com", subject: "Local Reminder"))
        _ = try store.upsertMessages(batch, account: account, generation: 1)

        var listed: [SuperhumanReminderEmailItem] = []
        let listStatements = try traceStatements(store) {
            listed = try store.superhumanReminderEmails(account: account, limit: 12)
        }
        #expect(listed.count == 12)
        #expect(listed.allSatisfy { $0.isHidden && $0.match == .sameConversation })
        // Batched preload avoids 2 queries per thread (which would be 24+ statements for 12 threads).
        #expect(listStatements.count <= 6, "superhumanReminderEmails ran \(listStatements.count) statements:\n\(listStatements)")

        let ref = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t-sh-0")))
        var detail: ThreadDetail?
        let detailStatements = try traceStatements(store) {
            detail = try store.threadDetail(ref.rowID)
        }
        let unwrapped = try #require(detail)
        #expect(unwrapped.hiddenMessageIDs.count == 1)
        let remMessage = try #require(try store.message(account: account, gmailMessageID: GmailMessageID("rem-0")))
        #expect(unwrapped.hiddenMessageIDs == [remMessage.id])
        #expect(detailStatements.filter { $0.contains("FROM messages WHERE tid = ?") }.count == 1, "\(detailStatements)")

        // Fire a local reminder on t-local-rem so both local and Superhuman reminder-return paths are exercised in one page.
        let localRef = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t-local-rem")))
        let fireAt = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try store.write { db in try ReminderMutations.set(localRef, dueAt: fireAt, condition: .always, in: db) }
        let reminder = try #require(try store.activeReminders(account: account, limit: 1).first)
        _ = try store.fireReminder(reminder.reminder.id, now: fireAt, satisfied: false)

        var page = ThreadPage(items: [])
        let pageStatements = try traceStatements(store) {
            page = try store.threadPage(view: .system(account, .inbox), after: nil, limit: 20)
        }
        #expect(page.items.first { $0.id == localRef.rowID }?.returnedByReminder == true)
        #expect(page.items.first { $0.id == ref.rowID }?.returnedByReminder == true)
        // Batched superhumanReturns loads messages in one query instead of per-thread.
        #expect(pageStatements.count <= 12, "threadPage with 13 boosted threads ran \(pageStatements.count) statements:\n\(pageStatements)")
    }
}
