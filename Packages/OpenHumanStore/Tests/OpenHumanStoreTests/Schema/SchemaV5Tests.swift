import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

let schemaV5DraftColumns = ["gone_check_json", "gmail_seen_at"]

// Takes a file back to a v5 store: v6 to v8 come off, newest first, and every row stays. Call it outside a transaction:
// foreign keys go off around the queue rebuild, since dropping the queue table with them on would empty
// pending_op_messages and clear depends_on.
func dropMigrationsAfterV5(_ db: Database) throws {
    try db.execute(sql: "PRAGMA foreign_keys = OFF")
    let outcome = Result { try db.inTransaction { try removeMigrationsAfterV5(db); return .commit } }
    try db.execute(sql: "PRAGMA foreign_keys = ON")
    try outcome.get()
}

private func removeMigrationsAfterV5(_ db: Database) throws {
    // Schema v6 rebuilt the queue table with a wider kind list; put back the table as version 5 left it, with its rows
    let reference = try DatabaseQueue()
    try MailStore.migrator().migrate(reference, upTo: "v5")
    let earlierQueueSQL = try reference.read { ref in
        try String.fetchAll(ref, sql: "SELECT sql FROM sqlite_master WHERE tbl_name = 'pending_operations' AND sql IS NOT NULL ORDER BY type DESC")
    }
    try db.execute(sql: "CREATE TEMP TABLE pending_operations_saved AS SELECT * FROM pending_operations")
    try db.execute(sql: "DROP TABLE pending_operations")
    for statement in earlierQueueSQL { try db.execute(sql: statement) }
    try db.execute(sql: "INSERT INTO pending_operations SELECT * FROM pending_operations_saved")
    try db.execute(sql: "DROP TABLE temp.pending_operations_saved")
    // A caller that already took schema v3 off wants the v2 indexes only
    if try Int.fetchOne(db, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v3'") == 0 {
        for name in v3Indexes { try db.execute(sql: "DROP INDEX IF EXISTS \(name)") }
    }
    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier IN ('v8', 'v7', 'v6')")
    for table in ["sync_id_renames", "removed_default_splits"] { try db.execute(sql: "DROP TABLE IF EXISTS \(table)") }
    for trigger in ["splits_sync_id_ai", "snippets_sync_id_ai"] { try db.execute(sql: "DROP TRIGGER IF EXISTS \(trigger)") }
    for index in ["splits_sync_id", "snippets_sync_id", "importance_rules_sync_id"] {
        try db.execute(sql: "DROP INDEX IF EXISTS \(index)")
    }
    for table in ["splits", "snippets", "importance_rules"] { try db.execute(sql: "ALTER TABLE \(table) DROP COLUMN sync_id") }
}

func dropMigrationsAfterV3(_ db: Database) throws {
    try dropMigrationsAfterV5(db)
    for column in schemaV5DraftColumns.reversed() {
        try db.execute(sql: "ALTER TABLE drafts DROP COLUMN \(column)")
    }
    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v5'")
    try db.execute(sql: "ALTER TABLE drafts DROP COLUMN synced_digest")
    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v4'")
}

@Suite struct SchemaV5Tests {
    @Test func v5AddsTwoNullableColumns() {
        let statements = SchemaV5.sql.split(separator: "\n").filter { !$0.hasPrefix("--") && !$0.isEmpty }.map(String.init)
        #expect(statements == ["ALTER TABLE drafts ADD COLUMN gone_check_json TEXT;",
                               "ALTER TABLE drafts ADD COLUMN gmail_seen_at INTEGER;"])
        #expect(MailStore.maxCompatLevel == 1, "nullable columns keep the compat level")
    }

    @Test func v4StoreUpgradesToV5AndKeepsItsDrafts() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let account = corpus.accounts[0]
        for subject in ["First", "Second"] {
            _ = try store.createDraft(account: account, mode: .new, replyTo: nil,
                                      content: MutationFixture.content(subject), origin: .user, reviewState: .none,
                                      agentNote: nil, extraHeaders: [:])
        }
        let location = store.location
        func drafts(_ db: Database) throws -> [String] {
            try Row.fetchAll(db, sql: """
                SELECT draft_uuid, subject, state, local_version, synced_version, synced_digest FROM drafts ORDER BY draft_uuid
                """).map { $0.description }
        }
        let before = try store.read(drafts)
        #expect(before.count == 2)
        try store.close()

        let file = try DatabaseQueue(path: location.databaseURL.path)
        try file.writeWithoutTransaction { db in
            try dropMigrationsAfterV5(db)
            for column in schemaV5DraftColumns.reversed() {
                try db.execute(sql: "ALTER TABLE drafts DROP COLUMN \(column)")
            }
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v5'")
        }
        let v4Columns = try file.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('drafts') ORDER BY cid")
        }
        #expect(v4Columns.allSatisfy { !schemaV5DraftColumns.contains($0) }, "the file is now a v4 store")
        try file.close()

        let (again, _) = try openTemp(dir: dir)
        let columns = try again.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('drafts') ORDER BY cid")
        }
        #expect(columns == v4Columns + schemaV5DraftColumns)
        let after = try again.read(drafts)
        #expect(after == before)
        let marked = try again.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM drafts WHERE gone_check_json IS NOT NULL OR gmail_seen_at IS NOT NULL
                """)
        }
        #expect(marked == 0)
        let applied = try again.doctor().appliedMigrations
        #expect(applied == MailStore.migrator().migrations)
        let integrity = try again.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }
        #expect(integrity == "ok")
    }

    // Another build may have recorded its own "v5" (the iOS branches did, before renumbering). This build then skips
    // its v5, and the missing columns are added on open instead of failing every upload and send record
    @Test func aStoreThatRecordedAnotherV5GetsTheColumnsOnOpen() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let location = store.location
        try store.close()

        let file = try DatabaseQueue(path: location.databaseURL.path)
        try file.writeWithoutTransaction { db in
            for column in schemaV5DraftColumns.reversed() {
                try db.execute(sql: "ALTER TABLE drafts DROP COLUMN \(column)")
            }
        }
        let applied = try file.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations WHERE identifier = 'v5'")
        }
        #expect(applied == ["v5"], "v5 is recorded, its columns are not there")
        try file.close()

        let (again, _) = try openTemp(dir: dir)
        let columns = try again.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('drafts')")
        }
        #expect(schemaV5DraftColumns.allSatisfy { columns.contains($0) })
        try again.write { db in try SchemaV5.addMissingColumns(db) }
        let integrity = try again.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }
        #expect(integrity == "ok")
    }

    @Test func addingTheV5ColumnsIsIdempotent() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE drafts (draft_uuid TEXT PRIMARY KEY)")
            try SchemaV5.addMissingColumns(db)
            try SchemaV5.addMissingColumns(db)
        }
        let columns = try queue.read { db in try db.columns(in: "drafts").map(\.name) }
        #expect(columns == ["draft_uuid"] + schemaV5DraftColumns)
    }
}
