import GRDB

/// Columns that a skipped migration would have added. GRDB records only identifiers, and an earlier iOS build registered
/// its own "v4" and "v5" for other changes, so a store that ran those never runs the drafts migrations of the same name.
/// Every step checks before it acts, and the added columns are nullable, so older binaries still open the file.
enum SchemaRepair {
    // A 'done' row is never picked up by the maintenance runner, so it only records that this file was repaired
    static let repairedTask = "schema_renumber_repaired"

    /// Adds what a skipped version would have added. Returns whether a column was added.
    // Only a migrator that knows a version repairs it (tests open files with older migrators)
    @discardableResult
    static func addMissingColumns(_ db: Database, known: Set<String>) throws -> Bool {
        guard try db.tableExists("drafts") else { return false }
        let before = try db.columns(in: "drafts").count
        if known.contains("v4") { try addSyncedDigest(db) }
        if known.contains("v5") { try SchemaV5.addMissingColumns(db) }
        return try db.columns(in: "drafts").count != before
    }

    static func addSyncedDigest(_ db: Database) throws {
        guard try db.tableExists("drafts") else { return }
        if try db.columns(in: "drafts").contains(where: { $0.name == "synced_digest" }) { return }
        try db.execute(sql: "ALTER TABLE drafts ADD COLUMN synced_digest TEXT")
    }

    // Whether the file lacks something a version it has recorded would have added
    static func isPending(_ db: Database, known: Set<String>, applied: Set<String>) throws -> Bool {
        guard try db.tableExists("drafts") else { return false }
        let draftColumns = Set(try db.columns(in: "drafts").map(\.name))
        if known.contains("v4"), applied.contains("v4"), !draftColumns.contains("synced_digest") { return true }
        if known.contains("v5"), applied.contains("v5"),
           !draftColumns.isSuperset(of: ["gone_check_json", "gmail_seen_at"]) { return true }
        if known.contains("v6"), applied.contains("v6"), try SchemaV6.needsRebuild(db) { return true }
        return false
    }

    /// Records, inside the file, that it was repaired or ran migrations under another build's numbering.
    // Why: a repair appends columns in another order than a fresh store, so its schema text never matches a fresh one;
    // without this mark a DEBUG build would take the repaired file for a stale schema and erase it on the next launch
    static func markRepaired(_ db: Database) throws {
        guard try db.tableExists("maintenance_tasks") else { return }
        try db.execute(sql: """
            INSERT OR IGNORE INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, 'done', NULL, ?)
            """, arguments: [repairedTask, nowMillis()])
    }

    static func wasRepaired(_ db: Database) throws -> Bool {
        guard try db.tableExists("maintenance_tasks") else { return false }
        return try Int.fetchOne(db, sql: "SELECT 1 FROM maintenance_tasks WHERE task = ?", arguments: [repairedTask]) != nil
    }
}
