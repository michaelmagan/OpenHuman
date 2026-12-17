import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Synchronization
import Testing
@testable import OpenHumanStore

private let v3Indexes = ["messages_body_stored", "messages_draft_or_spam", "messages_need_body_visible", "pending_ops_depends_on"]

private final class StatementLog: Sendable {
    let sql = Mutex<[String]>([])
}

// The in-memory store runs reads and writes on one connection, so a trace set on it sees every production statement
private func capturedStatements(_ store: MailStore, _ body: () throws -> Void) throws -> [String] {
    let log = StatementLog()
    try store.writeOutsideTransaction { db in
        db.trace(options: .statement) { event in
            if case let .statement(statement) = event { log.sql.withLock { $0.append(statement.sql) } }
        }
    }
    defer { _ = try? store.writeOutsideTransaction { db in db.trace(options: [], nil) } }
    try body()
    return log.sql.withLock { $0 }
}

private func queryPlan(_ store: MailStore, _ sql: String) throws -> String {
    try store.writeOutsideTransaction { db in
        let statement = try db.makeStatement(sql: "EXPLAIN QUERY PLAN " + sql)
        statement.setUncheckedArguments(StatementArguments(Array(repeating: 1, count: 40)))
        return try Row.fetchAll(statement).map { $0["detail"] as String }.joined(separator: "\n")
    }
}

private func statisticsRows(_ store: MailStore, table: String) throws -> Int {
    try store.read { db in
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'sqlite_stat1'") == 1 else { return 0 }
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_stat1 WHERE tbl = ?", arguments: [table]) ?? 0
    }
}

// Every 0/1 flag combination and body_state 0-3 across the corpus messages
private func mixFlags(_ store: MailStore) throws {
    try store.write { db in
        try db.execute(sql: """
            UPDATE messages SET is_draft = mid % 2, in_spam = (mid / 2) % 2, in_trash = (mid / 4) % 2, body_state = (mid / 8) % 4
            """)
    }
}

private func indexNames(_ db: Database) throws -> [String] {
    try String.fetchAll(db, sql: """
        SELECT name FROM sqlite_master WHERE type = 'index' AND name IN ('\(v3Indexes.joined(separator: "', '"))') ORDER BY name
        """)
}

@Suite struct SchemaV3Tests {
    @Test func v3IsIndexesOnly() {
        let statements = SchemaV3.sql.split(separator: "\n").filter { !$0.hasPrefix("--") && !$0.isEmpty }
        #expect(statements.count == v3Indexes.count)
        #expect(statements.allSatisfy { $0.hasPrefix("CREATE INDEX ") && $0.hasSuffix(";") })
        #expect(Set(statements.map { String($0.split(separator: " ")[2]) }) == Set(v3Indexes))
        #expect(MailStore.maxCompatLevel == 1, "indexes keep the compat level")
    }

    @Test func v2StoreUpgradesToV3() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let location = store.location
        func facts(_ db: Database) throws -> [Int] {
            try ["accounts", "threads", "messages", "message_bodies", "labels", "thread_labels"].map {
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1
            }
        }
        let before = try store.read(facts)
        try store.close()

        // The queue table as version 2 wrote it (schema v4 widens its kind list), read from a fresh version-2 database
        let v2Database = try DatabaseQueue()
        try MailStore.migrator().migrate(v2Database, upTo: "v2")
        let v2QueueSQL = try v2Database.read { db in
            try String.fetchAll(db, sql: """
                SELECT sql FROM sqlite_master WHERE tbl_name = 'pending_operations' AND sql IS NOT NULL ORDER BY type DESC
                """)
        }
        let file = try DatabaseQueue(path: location.databaseURL.path)
        try file.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "DROP TABLE pending_operations")
            for statement in v2QueueSQL { try db.execute(sql: statement) }
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            // Schema v5 added a sync id column, two triggers and unique indexes
            for trigger in ["splits_sync_id_ai", "snippets_sync_id_ai"] { try db.execute(sql: "DROP TRIGGER IF EXISTS \(trigger)") }
            for index in ["splits_sync_id", "snippets_sync_id", "importance_rules_sync_id"] {
                try db.execute(sql: "DROP INDEX IF EXISTS \(index)")
            }
            for table in ["splits", "snippets", "importance_rules"] { try db.execute(sql: "ALTER TABLE \(table) DROP COLUMN sync_id") }
            // Schema v6 added two tables
            for table in ["sync_id_renames", "removed_default_splits"] { try db.execute(sql: "DROP TABLE IF EXISTS \(table)") }
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier IN ('v3', 'v4', 'v5', 'v6')")
            for name in v3Indexes { try db.execute(sql: "DROP INDEX IF EXISTS \(name)") }
        }
        #expect(try file.read(indexNames).isEmpty, "the file is now a v2 store")
        try file.close()
        #if DEBUG
        #expect(!MailStore.schemaChangeWouldErase(location), "v1 and v2 are unchanged, so the upgrade keeps the data")
        #endif

        let (again, _) = try openTemp(dir: dir)
        #expect(try again.read(indexNames) == v3Indexes)
        #expect(try again.read(facts) == before)
        #expect(try again.doctor().appliedMigrations == ["v1", "v2", "v3", "v4", "v5", "v6"])
        #expect(try again.accounts().map(\.email).sorted() == ["user0@example.com", "user1@example.com"])
        #expect(try again.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }.isEmpty)
        #expect(try again.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") } == "ok")
        #expect(try again.indexableCount(account: corpus.accounts[0]) > 0)
        let backups = try FileManager.default.contentsOfDirectory(atPath: location.directory.path).filter { $0.contains(".pre-erase-") }
        #expect(backups.isEmpty)
    }

    @Test func aV2OnlyBinaryOpensAV3FileAsIs() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try store.addAccount(email: "v3@example.com", displayName: nil, scopes: [])
        try store.close()
        var v2Only = DatabaseMigrator()
        v2Only.registerMigration("v1") { db in try db.execute(sql: SchemaV1.sql) }
        v2Only.registerMigration("v2") { db in try db.execute(sql: SchemaV2.sql) }
        let pool = try DatabasePool(path: store.location.databaseURL.path)
        try MailStore.migrateIfNeeded(pool, migrator: v2Only)
        #expect(try pool.read { try String.fetchAll($0, sql: "SELECT email FROM accounts") } == ["v3@example.com"])
        #expect(try pool.read(indexNames) == v3Indexes)
        try pool.close()
        #if DEBUG
        #expect(!MailStore.schemaChangeWouldErase(store.location, migrator: v2Only))
        #endif
    }

    @Test func productionCountsAndGarbageCollectionUseTheV3Indexes() throws {
        let store = try MailStore.openInMemoryForTesting()
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        try mixFlags(store)
        try store.setSetting(.bodyMaxMessages, Optional(1_000_000), scope: .global)
        let account = corpus.accounts[0]

        let searchSQL = try capturedStatements(store) {
            _ = try store.search(try store.parseSearch("invoice"), accounts: nil, after: nil, limit: 20)
        }
        let incomplete = try #require(searchSQL.first { $0.contains("SELECT count(*) FROM messages WHERE account_id IN") },
                                      "the search ran its bodies-partially-indexed count")
        let semanticSQL = try capturedStatements(store) {
            _ = try store.indexableCount(account: account)
            _ = try store.bodyDownloadStatus(account: account)
        }
        let indexable = try #require(semanticSQL.first { $0.contains("is_draft = 1 OR in_spam = 1") })
        let stored = try #require(semanticSQL.first { $0.contains("body_state = 2") })
        let gcSQL = try capturedStatements(store) { try store.garbageCollectOperations(now: Date()) }
        let gc = try #require(gcSQL.first { $0.contains("DELETE FROM pending_operations") })
        // The shape of the dependents lookups in the queue, draft and mutation code
        let dependents = "SELECT count(*) FROM pending_operations WHERE depends_on = ? AND status IN ('pending', 'in_flight')"

        // Without statistics (a fresh store), and again after open and maintenance have written them
        let (file, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try SyntheticCorpus.generate(.small, in: file)
        try mixFlags(file)
        try file.close()
        let (analyzed, _) = try openTemp(dir: dir)
        _ = try analyzed.runIdleMaintenance(force: true)
        #expect(try statisticsRows(analyzed, table: "messages") > 0)

        for target in [store, analyzed] {
            let incompletePlan = try queryPlan(target, incomplete)
            #expect(incompletePlan.contains("USING COVERING INDEX messages_need_body_visible"), "\(incompletePlan)")
            let indexablePlan = try queryPlan(target, indexable)
            #expect(indexablePlan.contains("USING COVERING INDEX messages_draft_or_spam"), "\(indexablePlan)")
            #expect(!indexablePlan.contains("SCAN messages") && !indexablePlan.contains("USING INDEX"), "\(indexablePlan)")
            let storedPlan = try queryPlan(target, stored)
            #expect(storedPlan.contains("USING COVERING INDEX messages_body_stored"), "\(storedPlan)")
            let gcPlan = try queryPlan(target, gc)
            #expect(gcPlan.contains("SEARCH d USING INDEX pending_ops_depends_on"), "the NOT EXISTS probe:\n\(gcPlan)")
            #expect(!gcPlan.contains("SCAN d"), "\(gcPlan)")
            let dependentsPlan = try queryPlan(target, dependents)
            #expect(dependentsPlan.contains("pending_ops_depends_on"), "\(dependentsPlan)")
        }
        let fresh = try queryPlan(store, gc)
        #expect(!fresh.contains("SCAN"), "the ON DELETE SET NULL action seeks depends_on too:\n\(fresh)")
        try analyzed.close()
    }

    @Test func countsMatchAReferenceThatReadsEveryRow() throws {
        let store = try MailStore.openInMemoryForTesting()
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        try mixFlags(store)
        for account in corpus.accounts {
            let reference = try store.read { db in
                (indexable: try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM messages NOT INDEXED WHERE account_id = ? AND is_draft = 0 AND in_spam = 0
                    """, arguments: [account.rawValue]) ?? -1,
                 stored: try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM messages NOT INDEXED WHERE account_id = ? AND body_state = 2
                    """, arguments: [account.rawValue]) ?? -1,
                 total: try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE account_id = ?",
                                         arguments: [account.rawValue]) ?? -1)
            }
            #expect(reference.indexable > 0 && reference.indexable < reference.total, "the mix has eligible and ineligible rows")
            #expect(reference.stored > 0 && reference.stored < reference.total)
            #expect(try store.indexableCount(account: account) == reference.indexable)
            #expect(try store.read { try Int.fetchOne($0, sql: MailStore.storedBodyCountSQL, arguments: [account.rawValue]) }
                    == reference.stored)
            try store.setSetting(.bodyMaxMessages, Optional(reference.stored), scope: .global)
            #expect(try store.bodyDownloadStatus(account: account) == .capped)
            try store.setSetting(.bodyMaxMessages, Optional(reference.stored + 1), scope: .global)
            #expect(try store.bodyDownloadStatus(account: account) == .downloading)
        }
        let incomplete = try store.read { db in
            (indexed: try Int.fetchOne(db, sql: """
                SELECT count(*) FROM messages WHERE account_id IN (?, ?)
                AND body_state < 2 AND in_trash = 0 AND in_spam = 0 AND is_draft = 0
                """, arguments: [corpus.accounts[0].rawValue, corpus.accounts[1].rawValue]) ?? -1,
             reference: try Int.fetchOne(db, sql: """
                SELECT count(*) FROM messages NOT INDEXED WHERE account_id IN (?, ?)
                AND body_state < 2 AND in_trash = 0 AND in_spam = 0 AND is_draft = 0
                """, arguments: [corpus.accounts[0].rawValue, corpus.accounts[1].rawValue]) ?? -1)
        }
        #expect(incomplete.indexed == incomplete.reference && incomplete.reference > 0)
        let page = try store.search(try store.parseSearch("invoice"), accounts: nil, after: nil, limit: 20)
        #expect(page.completeness.reasons.contains(.bodiesPartiallyIndexed(messages: incomplete.reference)))
    }

    @Test func garbageCollectionKeepsLiveParentsAndClearsTheOtherLinks() throws {
        let store = try MailStore.openInMemoryForTesting()
        let account = try store.addAccount(email: "gc@example.com", displayName: nil, scopes: [])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let t = Int64(now.timeIntervalSince1970 * 1000)
        let old = t - 2 * 3_600_000
        try store.write { db in
            func op(_ id: Int64, _ status: String, updated: Int64, dependsOn: Int64? = nil) throws {
                try db.execute(sql: """
                    INSERT INTO pending_operations (op_id, account_id, kind, payload_json, status, depends_on, created_at, updated_at)
                    VALUES (?, ?, 'create_label', '{"name":"X"}', ?, ?, ?, ?)
                    """, arguments: [id, account.rawValue, status, dependsOn, updated, updated])
            }
            try op(1, "succeeded", updated: old)
            try op(2, "pending", updated: t, dependsOn: 1)
            try op(3, "succeeded", updated: old)
            try op(4, "in_flight", updated: t, dependsOn: 3)
            try op(5, "succeeded", updated: old)
            try op(6, "failed", updated: t, dependsOn: 5)
            try op(7, "cancelled", updated: t, dependsOn: 5)
            try op(8, "cancelled", updated: old)
            try op(9, "failed", updated: old)
        }
        try store.garbageCollectOperations(now: now)
        let rows = try store.read { db in
            try Row.fetchAll(db, sql: "SELECT op_id, depends_on FROM pending_operations ORDER BY op_id")
                .map { (id: $0["op_id"] as Int64, dependsOn: $0["depends_on"] as Int64?) }
        }
        #expect(rows.map(\.id) == [1, 2, 3, 4, 6, 7, 9], "a parent of a pending or in-flight op stays; a recent failure stays")
        let links = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.dependsOn ?? 0) })
        #expect(links[2] == 1 && links[4] == 3)
        #expect(links[6] == 0 && links[7] == 0, "ON DELETE SET NULL cleared the deleted parent's links")
    }

    @Test func openAndMaintenanceKeepPlannerStatisticsWithoutFailing() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try statisticsRows(store, table: "messages") == 0, "empty tables have nothing to analyze")
        try SyntheticCorpus.generate(.small, in: store)
        try store.close()

        let (again, _) = try openTemp(dir: dir)
        #expect(try statisticsRows(again, table: "messages") > 0, "open analyzes tables that were never analyzed")
        #expect(try statisticsRows(again, table: "threads") > 0)
        let report = try again.runIdleMaintenance(force: true)
        #expect(report.quickCheck == "ok" && report.checkpointed)
        #expect(try statisticsRows(again, table: "messages") > 0)
        #if DEBUG
        try again.close()
        #expect(!MailStore.schemaChangeWouldErase(StoreLocation(directory: dir)), "sqlite_stat1 is not a schema change")
        let (third, _) = try openTemp(dir: dir)
        #expect(try third.accounts().count == 2)
        try third.close()
        #else
        try again.close()
        #endif

        let (readOnly, _) = try openTemp(readOnly: true, dir: dir)
        #expect(try readOnly.accounts().count == 2)
        try readOnly.close()

        let memory = try MailStore.openInMemoryForTesting()
        try SyntheticCorpus.generate(.small, in: memory)
        #expect(try statisticsRows(memory, table: "messages") == 0)
        _ = try memory.runIdleMaintenance(force: true)
        #expect(try statisticsRows(memory, table: "messages") > 0, "idle maintenance analyzes too")
    }
}
