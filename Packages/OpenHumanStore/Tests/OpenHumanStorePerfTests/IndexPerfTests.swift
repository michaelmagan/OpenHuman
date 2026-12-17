import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore
#if canImport(Darwin)
import Darwin
#endif

// Run the same command on the base commit and on this branch to compare: the samples without a budget are informational
@Suite(.serialized) struct IndexPerfTests {
    private static func config() -> SyntheticCorpus.Config {
        switch PerfEnvironment.corpusName {
        case "small": return .small
        case "spec": return .spec
        default: return .perf
        }
    }

    private enum Budget {
        static let upgrade = 3_000.0
    }

    private static let v3Indexes = ["messages_body_stored", "messages_draft_or_spam", "messages_need_body_visible",
                                    "pending_ops_depends_on"]

    // The statement in MailStore+Searching.incompleteReasons, for every account
    private static func incompleteCountSQL(accounts: Int) -> String {
        """
        SELECT count(*) FROM messages WHERE account_id IN (\(Array(repeating: "?", count: accounts).joined(separator: ", ")))
        AND body_state < 2 AND in_trash = 0 AND in_spam = 0 AND is_draft = 0
        """
    }

    @Test(.enabled(if: PerfEnvironment.enabled)) func indexedCountsGarbageCollectionAndUpgrade() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("oh-perf-index-\(UUID().uuidString)") // temp-ok: removed by the defer below
        defer { try? FileManager.default.removeItem(at: dir) }
        let location = StoreLocation(directory: dir)
        func open() throws -> MailStore {
            try MailStore.open(StoreOptions(location: location, processKind: .test, appVersion: "perf"))
        }
        var report = PerfReport()

        var store = try open()
        let config = Self.config()
        let corpus = try SyntheticCorpus.generate(config, in: store)
        let accounts = corpus.accounts
        // 70% of bodies missing, as with a body cap or during backfill
        try store.write { try $0.execute(sql: "UPDATE messages SET body_state = 0 WHERE mid % 10 < 7") }
        try store.close()

        let clock = ContinuousClock()
        var upgrade: [Double] = []
        for _ in 0..<3 {
            let file = try DatabaseQueue(path: location.databaseURL.path)
            try file.write { db in
                for name in Self.v3Indexes { try db.execute(sql: "DROP INDEX IF EXISTS \(name)") }
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v3'")
                try db.execute(sql: "ALTER TABLE drafts DROP COLUMN synced_digest")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v4'")
                // A v2 store has never been analyzed, so each open below pays for the first statistics too
                if try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'sqlite_stat1'") == 1 {
                    try db.execute(sql: "DELETE FROM sqlite_stat1")
                }
            }
            try file.close()
            var opened: MailStore?
            upgrade.append(milliseconds(try clock.measure { opened = try open() })) // flake-ok: opt-in perf suite measures wall time
            try opened?.close()
        }
        report.add(Sample(name: "open of a v2 store (v3 migration + planner statistics)", budgetMs: Budget.upgrade, millis: upgrade))

        // Statistics now come from PRAGMA optimize at open (analysis_limit 400), not from a full ANALYZE
        store = try open()
        let account = accounts[0]
        let accountIDs = accounts.map { $0.rawValue.databaseValue }

        report.add(try measure("search incompleteness count, \(accounts.count) accounts", budgetMs: nil, samples: 100) { _ in
            _ = try store.read { try Int.fetchOne($0, sql: Self.incompleteCountSQL(accounts: accountIDs.count),
                                                  arguments: StatementArguments(accountIDs)) }
        })
        report.add(try measure("indexableCount", budgetMs: nil, samples: 100) { _ in
            _ = try store.indexableCount(account: account)
        })
        try store.setSetting(.bodyMaxMessages, Optional(10_000_000), scope: .global)
        report.add(try measure("bodyDownloadStatus (capped)", budgetMs: nil, samples: 100) { _ in
            _ = try store.bodyDownloadStatus(account: account)
        })

        let now = Date()
        let t = Int64(now.timeIntervalSince1970 * 1000)
        var gc: [Double] = []
        for _ in 0..<10 {
            try Self.seedOperations(store, account: account, now: t)
            gc.append(milliseconds(try clock.measure { try store.garbageCollectOperations(now: now) })) // flake-ok: opt-in perf suite measures wall time
            let left = try store.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM pending_operations") ?? -1 }
            if left != 1_000 { Issue.record("queue GC kept \(left) of 2,000 ops; expected 1,000") }
            try store.write { try $0.execute(sql: "DELETE FROM pending_operations") }
        }
        report.add(Sample(name: "queue GC 2,000 ops (half deletable)", budgetMs: nil, millis: gc))

        let rssBefore = Self.residentMegabytes()
        report.add(try measure("live window 2000 rows re-fetch", budgetMs: nil, samples: 30) { _ in
            _ = try store.read { try MailStore.window(view: .system(account, .allMail), limit: 2000, in: $0) }
        })
        let rssAfterWindow = Self.residentMegabytes()
        let query = try store.parseSearch("invoice meeting")
        report.add(try measure("search, 2 free-text terms", budgetMs: nil, samples: 30) { _ in
            _ = try store.search(query, accounts: nil, after: nil, limit: 50)
        })
        let rssAfterSearch = Self.residentMegabytes()
        func mb(_ value: Double?) -> String { value.map { String(format: "%.1f MB", $0) } ?? "n/a" }
        report.notes.append("resident memory: \(mb(rssBefore)) before the window loop, \(mb(rssAfterWindow)) after it, "
                            + "\(mb(rssAfterSearch)) after the search loop")

        if PerfEnvironment.corpusName != "small" {
            try Self.expectHotPlans(store)
        } else {
            report.notes.append("small corpus: query plans are checked on perf and spec only")
        }
        try store.close()

        let header = [
            "build: \(PerfEnvironment.buildKind) (budgets are for release builds on Apple silicon)",
            "corpus: \(PerfEnvironment.corpusName): \(corpus.accounts.count) accounts, \(corpus.messageCount) messages, 70% without bodies",
            "host: \(ProcessInfo.processInfo.processorCount) cores, \(ProcessInfo.processInfo.operatingSystemVersionString)",
        ]
        let text = report.render(header: header)
        print(text)
        if let path = PerfEnvironment.reportPath { try? text.write(toFile: path + ".indexes.txt", atomically: true, encoding: .utf8) }
        if PerfEnvironment.enforce {
            for s in report.samples where !s.withinBudget { Issue.record("over budget: \(s.name) p95 \(s.p95) ms > \(s.budgetMs ?? 0) ms") }
        }
    }

    // 1,000 old finished ops with no live dependents (deletable; every second one points at its predecessor, so the
    // ON DELETE SET NULL action runs), and 500 old finished parents each held by one pending dependent.
    private static func seedOperations(_ store: MailStore, account: AccountID, now t: Int64) throws {
        let old = t - 2 * 3_600_000
        try store.write { db in
            let insert = try db.makeStatement(sql: """
                INSERT INTO pending_operations (op_id, account_id, kind, payload_json, status, depends_on, created_at, updated_at)
                VALUES (?, ?, 'create_label', '{"name":"X"}', ?, ?, ?, ?)
                """)
            for k in 0..<2_000 {
                let id = Int64(k + 1)
                let status: String
                let parent: Int64?
                let updated: Int64
                switch k {
                case 0..<1_000:
                    status = "succeeded"; parent = k % 2 == 1 ? id - 1 : nil; updated = old
                case 1_000..<1_500:
                    status = "succeeded"; parent = nil; updated = old
                default:
                    status = "pending"; parent = id - 500; updated = t
                }
                try insert.execute(arguments: [id, account.rawValue, status, parent, updated, updated])
            }
        }
    }

    // The hot-path plan checks of StorePerformanceTests, with statistics from PRAGMA optimize, plus the v3 indexes
    private static func expectHotPlans(_ store: MailStore) throws {
        func plan(_ sql: String) throws -> String {
            try store.read { db in
                let st = try db.makeStatement(sql: "EXPLAIN QUERY PLAN " + sql)
                st.setUncheckedArguments(StatementArguments(Array(repeating: 1, count: 40)))
                return try Row.fetchAll(st).map { $0["detail"] as String }.joined(separator: "\n")
            }
        }
        let page = try plan("""
            SELECT \(MailStore.listColumns), tl.sort_at, tl.unread FROM thread_labels AS tl JOIN threads AS t ON t.tid = tl.tid
            WHERE tl.label_rid = ? AND (tl.sort_at, tl.tid) < (?, ?) ORDER BY tl.sort_at DESC, tl.tid DESC LIMIT 51
            """)
        #expect(page.contains("SEARCH tl USING PRIMARY KEY") && page.contains("SEARCH t USING INTEGER PRIMARY KEY") && !page.contains("TEMP B-TREE"), "\(page)")
        let detail = try plan("SELECT * FROM messages WHERE tid = ? ORDER BY internal_date ASC, mid ASC")
        #expect(detail.contains("messages_by_thread") && !detail.contains("TEMP B-TREE"), "\(detail)")
        let attachments = try plan("SELECT * FROM attachments WHERE mid IN (?, ?, ?, ?, ?)")
        #expect(!attachments.contains("SCAN attachments"), "\(attachments)")
        let from = try plan("""
            SELECT tid, internal_date FROM messages WHERE account_id = 1 AND from_email = 'x@example.com' AND in_trash = 0
            ORDER BY internal_date DESC LIMIT 500
            """)
        #expect(from.contains("messages_by_from") && !from.contains("TEMP B-TREE"), "\(from)")

        let incomplete = try plan(incompleteCountSQL(accounts: 2))
        #expect(incomplete.contains("USING COVERING INDEX messages_need_body_visible"), "\(incomplete)")
        let indexable = try plan(MailStore.indexableCountSQL)
        #expect(indexable.contains("USING COVERING INDEX messages_draft_or_spam") && !indexable.contains("SCAN messages"), "\(indexable)")
        let stored = try plan(MailStore.storedBodyCountSQL)
        #expect(stored.contains("USING COVERING INDEX messages_body_stored"), "\(stored)")
        let gc = try store.writeOutsideTransaction { db in
            let st = try db.makeStatement(sql: """
                EXPLAIN QUERY PLAN DELETE FROM pending_operations
                WHERE ((status IN ('succeeded', 'cancelled') AND updated_at < ?) OR (status = 'failed' AND updated_at < ?))
                  AND NOT EXISTS (SELECT 1 FROM pending_operations d
                                  WHERE d.depends_on = pending_operations.op_id AND d.status IN ('pending', 'in_flight'))
                """)
            st.setUncheckedArguments(StatementArguments([1, 1]))
            return try Row.fetchAll(st).map { $0["detail"] as String }.joined(separator: "\n")
        }
        #expect(gc.contains("pending_ops_depends_on") && !gc.contains("SCAN d"), "\(gc)")
    }

    private static func residentMegabytes() -> Double? {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : nil
        #else
        return nil
        #endif
    }
}
