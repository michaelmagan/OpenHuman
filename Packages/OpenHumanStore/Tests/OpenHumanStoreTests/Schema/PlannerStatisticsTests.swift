import Foundation
import GRDB
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

// FTS5 reads and deletes index blocks by rowid range and caches those statements per connection. Statistics on its
// shadow tables make the planner scan the whole index instead, so these checks run on the writer, which does the FTS writes.
// Connections may run in defensive mode, where even preparing a DELETE on a shadow table is refused outside FTS5 itself.
// The second query plans the same row search as FTS5's `DELETE FROM messages_fts_data WHERE id >= ? AND id <= ?`.
private let fullTextRangeQueries = [
    "SELECT id, block FROM messages_fts_data WHERE id >= ? AND id <= ?",
    "SELECT rowid FROM messages_fts_data WHERE id >= ? AND id <= ?",
]

private func plan(_ db: Database, _ sql: String) throws -> String {
    let statement = try db.makeStatement(sql: "EXPLAIN QUERY PLAN " + sql)
    statement.setUncheckedArguments([1, 2])
    return try Row.fetchAll(statement).map { $0["detail"] as String }.joined(separator: "\n")
}

private func expectRowidRangePlans(_ db: Database, _ when: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    for sql in fullTextRangeQueries {
        let detail = try plan(db, sql)
        #expect(detail.contains("USING INTEGER PRIMARY KEY") && !detail.contains("SCAN"),
                "\(when): \(sql) -> \(detail)", sourceLocation: sourceLocation)
    }
}

private func expectRowidRangePlans(_ store: MailStore, _ when: String,
                                   sourceLocation: SourceLocation = #_sourceLocation) throws {
    try store.writeOutsideTransaction { db in try expectRowidRangePlans(db, "\(when), writer", sourceLocation: sourceLocation) }
    try store.read { db in try expectRowidRangePlans(db, "\(when), reader", sourceLocation: sourceLocation) }
}

private func shadowStatisticsRows(_ db: Database) throws -> Int {
    guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'sqlite_stat1'") == 1 else { return 0 }
    return try Int.fetchOne(db, sql: """
        SELECT count(*) FROM sqlite_stat1 WHERE tbl IN (SELECT name FROM pragma_table_list WHERE type = 'shadow')
        """) ?? 0
}

private func tableStatisticsRows(_ db: Database, _ table: String) throws -> Int {
    guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'sqlite_stat1'") == 1 else { return 0 }
    return try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_stat1 WHERE tbl = ?", arguments: [table]) ?? 0
}

private let fewMessages = SyntheticCorpus.Config(accounts: 1, threads: 3, messages: 6, userLabels: 1, inboxThreads: 2,
                                                 bodyFraction: 1, bodyBytes: 200)

@Suite struct PlannerStatisticsTests {
    @Test func anEmptyStoreKeepsRowidPlansForTheFullTextIndex() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try store.read(shadowStatisticsRows) == 0)
        try expectRowidRangePlans(store, "empty store after open")

        _ = try store.runIdleMaintenance(force: true)
        #expect(try store.read(shadowStatisticsRows) == 0)
        try expectRowidRangePlans(store, "empty store after maintenance")
        try store.close()

        let (again, _) = try openTemp(dir: dir)
        #expect(try again.read(shadowStatisticsRows) == 0)
        try expectRowidRangePlans(again, "empty store after reopen")
        try again.close()
    }

    @Test func aStoreWithAFewMessagesKeepsRowidPlansAndTableStatistics() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try SyntheticCorpus.generate(fewMessages, in: store)
        #expect(try store.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM messages_fts_data") ?? 0 } > 0)
        try store.close()

        let (again, _) = try openTemp(dir: dir)
        #expect(try again.read(shadowStatisticsRows) == 0)
        #expect(try again.read { try tableStatisticsRows($0, "messages") } > 0, "ordinary tables are still analyzed")
        try expectRowidRangePlans(again, "a few messages after reopen")

        _ = try again.runIdleMaintenance(force: true)
        #expect(try again.read(shadowStatisticsRows) == 0)
        try expectRowidRangePlans(again, "a few messages after maintenance")
        try again.close()
    }

    @Test func openRemovesFullTextStatisticsAnEarlierBuildWrote() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let location = store.location
        try store.close()

        // What an earlier build ran at open: on an empty index it records 2 rows for messages_fts_data
        let file = try DatabaseQueue(path: location.databaseURL.path)
        try file.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA analysis_limit = 400; PRAGMA optimize = 0x10002")
            #expect(try shadowStatisticsRows(db) > 0)
            #expect(try plan(db, fullTextRangeQueries[0]).contains("SCAN"), "the stale statistics reproduce the full scan")
        }
        try file.close()

        let (again, _) = try openTemp(dir: dir)
        #expect(try again.read(shadowStatisticsRows) == 0)
        try expectRowidRangePlans(again, "after opening a store with stale statistics")
        try again.close()
    }

    @Test func inMemoryMaintenanceKeepsRowidPlans() throws {
        let store = try MailStore.openInMemoryForTesting()
        _ = try store.runIdleMaintenance(force: true)
        try expectRowidRangePlans(store, "empty in-memory store")
        try SyntheticCorpus.generate(fewMessages, in: store)
        _ = try store.runIdleMaintenance(force: true)
        #expect(try store.read(shadowStatisticsRows) == 0)
        #expect(try store.read { try tableStatisticsRows($0, "messages") } > 0)
        try expectRowidRangePlans(store, "in-memory store with a few messages")
    }
}
