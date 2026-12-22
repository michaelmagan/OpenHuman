import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

let schemaV5DraftColumns = ["gone_check_json", "gmail_seen_at"]

// Takes a file back to a v3 store: every migration after v3 comes off, newest first
func dropMigrationsAfterV3(_ db: Database) throws {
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
