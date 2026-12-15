import Foundation
import GRDB
import OpenHumanCore

// Planner statistics are refreshed on the writer at open and in idle maintenance. The refresh runs the ANALYZE steps
// that PRAGMA optimize (0x10000 also checks tables the writer has not queried) would run, each bounded by
// analysis_limit, so a run with fresh statistics costs almost nothing.
//
// FTS5 shadow tables (messages_fts_data and friends) are never analyzed. FTS5 reads and deletes index blocks with
// `WHERE id >= ? AND id <= ?` and caches those statements per connection. Statistics taken while the index is small
// (an empty index reports 2 rows) make the planner choose a full scan over the rowid range, so every later FTS write
// scans the whole index and a bulk sync turns quadratic. Without statistics the planner uses the rowid.
extension MailStore {
    static let statisticsAnalysisLimit = 400

    static func refreshPlannerStatistics(_ db: Database) throws {
        try db.execute(sql: "PRAGMA analysis_limit = \(statisticsAnalysisLimit)")
        // Only ordinary tables: pragma_table_list reports FTS5 shadow tables as 'shadow' and the FTS tables as 'virtual'
        let tables = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table'")
        let allowed = Set(tables.map(analyzeStep))
        // 0x01 lists the steps instead of running them; anything not an ordinary table is dropped
        let steps = try String.fetchAll(db, sql: "PRAGMA optimize = 0x10003").filter(allowed.contains)
        guard !steps.isEmpty else { return }
        try db.inTransaction {
            for step in steps { try db.execute(sql: step) }
            return .commit
        }
    }

    // Same text SQLite prints for an optimize step: ANALYZE "schema"."table" with embedded quotes doubled
    static func analyzeStep(_ table: String) -> String {
        "ANALYZE \"main\".\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    // The statistics tables (sqlite_stat1, sqlite_stat4) that hold rows for an FTS5 shadow table
    static func fullTextStatisticsTables(_ db: Database) throws -> [String] {
        try ["sqlite_stat1", "sqlite_stat4"].filter { table in
            let exists = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
                                          arguments: [table]) == 1
            guard exists else { return false }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM \(table)
                               WHERE tbl IN (SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'shadow'))
                """) == true
        }
    }
}
