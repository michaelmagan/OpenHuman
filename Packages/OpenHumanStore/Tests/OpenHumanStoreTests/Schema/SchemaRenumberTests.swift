import Foundation
import GRDB
import OpenHumanCore
import Testing
@testable import OpenHumanStore

// The iPhone branch first registered its own "v4" (queue rebuild), "v5" (sync ids) and "v6" (default splits) while main
// used v4 and v5 for draft columns. These tests build both kinds of earlier file and open them with the real migrator.

// The iPhone branch's migrations as it first registered them. "v4" is that build's SQL verbatim, so the file's schema
// text is what a real device holds. "v5" and "v6" run `SchemaV7.migrate` and `SchemaV8.migrate`, which are those
// versions' code unchanged under their new numbers, so the importance-rule backfill and the default-split ids run here.
private enum LegacyIOS {
    static let v4 = #"""
CREATE TABLE pending_operations_v4 (
  op_id            INTEGER PRIMARY KEY,
  account_id       INTEGER NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
  kind             TEXT NOT NULL CHECK (kind IN (
                     'modify_labels',
                     'trash',
                     'untrash',
                     'upsert_draft',
                     'delete_draft',
                     'send_draft',
                     'create_label',
                     'rename_label',
                     'delete_label')),
  payload_json     TEXT NOT NULL,
  status           TEXT NOT NULL DEFAULT 'pending'
                   CHECK (status IN ('pending','in_flight','succeeded','failed','cancelled')),
  attempts         INTEGER NOT NULL DEFAULT 0,
  not_before       INTEGER NOT NULL DEFAULT 0,
  next_retry_at    INTEGER NOT NULL DEFAULT 0,
  depends_on       INTEGER REFERENCES pending_operations(op_id) ON DELETE SET NULL,
  coalesce_key     TEXT,
  origin           TEXT NOT NULL DEFAULT 'app' CHECK (origin IN ('app','cli','scheduler','agent')),
  claimed_by       TEXT,
  claimed_at       INTEGER,
  last_error_code  TEXT,
  last_error_message TEXT,
  created_at       INTEGER NOT NULL,
  updated_at       INTEGER NOT NULL
);
INSERT INTO pending_operations_v4 (op_id, account_id, kind, payload_json, status, attempts, not_before, next_retry_at,
                                   depends_on, coalesce_key, origin, claimed_by, claimed_at, last_error_code,
                                   last_error_message, created_at, updated_at)
  SELECT op_id, account_id, kind, payload_json, status, attempts, not_before, next_retry_at, depends_on, coalesce_key,
         origin, claimed_by, claimed_at, last_error_code, last_error_message, created_at, updated_at
  FROM pending_operations;
DROP TABLE pending_operations;
ALTER TABLE pending_operations_v4 RENAME TO pending_operations;
CREATE INDEX pending_ops_ready  ON pending_operations (account_id, status, not_before, next_retry_at);
CREATE INDEX pending_ops_status ON pending_operations (status, updated_at);
-- The rebuild drops v3's index with the old table; dependents lookups, garbage collection and ON DELETE SET NULL need it.
CREATE INDEX pending_ops_depends_on ON pending_operations (depends_on);
"""#

    static func migrator() -> DatabaseMigrator {
        var legacy = DatabaseMigrator()
        legacy.registerMigration("v1") { db in try db.execute(sql: SchemaV1.sql) }
        legacy.registerMigration("v2") { db in try db.execute(sql: SchemaV2.sql) }
        legacy.registerMigration("v3") { db in try db.execute(sql: SchemaV3.sql) }
        legacy.registerMigration("v4") { db in try db.execute(sql: v4) }
        legacy.registerMigration("v5") { db in try SchemaV7.migrate(db) }
        legacy.registerMigration("v6") { db in try SchemaV8.migrate(db) }
        return legacy
    }

    /// The same build opening a store that main had taken to v4: main's v1 to v4 are recorded, so only "v5" and "v6" run
    static func migratorAfterMainV4() -> DatabaseMigrator {
        var legacy = DatabaseMigrator()
        legacy.registerMigration("v1") { db in try db.execute(sql: SchemaV1.sql) }
        legacy.registerMigration("v2") { db in try db.execute(sql: SchemaV2.sql) }
        legacy.registerMigration("v3") { db in try db.execute(sql: SchemaV3.sql) }
        legacy.registerMigration("v4") { db in try db.execute(sql: SchemaV4.sql) }
        legacy.registerMigration("v5") { db in try SchemaV7.migrate(db) }
        legacy.registerMigration("v6") { db in try SchemaV8.migrate(db) }
        return legacy
    }
}

private let draftColumns = ["synced_digest", "gone_check_json", "gmail_seen_at"]

private func columns(_ db: Database, _ table: String) throws -> Set<String> {
    Set(try db.columns(in: table).map(\.name))
}

private func queueAcceptsRenameLabel(_ db: Database) throws -> Bool {
    try queueAccepts(db, kind: "rename_label")
}

private func queueAccepts(_ db: Database, kind: String) throws -> Bool {
    try db.execute(sql: "SAVEPOINT probe")
    defer { try? db.execute(sql: "ROLLBACK TO probe; RELEASE probe") }
    do {
        try db.execute(sql: """
            INSERT INTO pending_operations (account_id, kind, payload_json, created_at, updated_at)
            VALUES (1, ?, '{}', 1, 1)
            """, arguments: [kind])
        return true
    } catch {
        return false
    }
}

private func seedAccount(_ db: Database) throws {
    try db.execute(sql: "INSERT INTO accounts (account_id, email, added_at, updated_at) VALUES (1, 'me@example.com', 100, 100)")
}

private func openDirectory(_ dir: URL) throws -> MailStore {
    try openTemp(dir: dir).store
}

private let legacyEmail = "me@example.com"
private let importantID = DefaultSplits.syncID(accountEmail: legacyEmail, kind: .important)
private let calendarID = DefaultSplits.syncID(accountEmail: legacyEmail, kind: .calendar)
private let plainRuleID = ImportanceRuleSyncID.make(accountEmail: legacyEmail, kind: "sender", value: "boss@acme.com",
                                                    effect: "important", splitSyncID: nil, source: "user")
private let exemptionBeforeID = ImportanceRuleSyncID.make(accountEmail: legacyEmail, kind: "sender", value: "dana@acme.com",
                                                          effect: "exempt_from_split", splitSyncID: "cal-local",
                                                          source: "user")
private let exemptionID = ImportanceRuleSyncID.make(accountEmail: legacyEmail, kind: "sender", value: "dana@acme.com",
                                                    effect: "exempt_from_split", splitSyncID: calendarID, source: "user")

/// An account made before sync ids: its two default splits (created with the account, one renamed by the user), a split
/// of the user's own, a rule and an exemption that names the Calendar split. Written before any sync-id column exists.
private func seedSplitsAndRules(_ db: Database) throws {
    try seedAccount(db)
    try db.execute(sql: """
        INSERT INTO labels (label_rid, account_id, key, kind, name, display_name, position, updated_at)
        VALUES (50, 1, 'oh:split:imp-local', 'split', 'Priority', 'Priority', 0, 100),
               (51, 1, 'oh:split:cal-local', 'split', 'Calendar', 'Calendar', 1, 100),
               (52, 1, 'oh:split:mine', 'split', 'Mine', 'Mine', 2, 900)
        """)
    try db.execute(sql: """
        INSERT INTO splits (split_id, account_id, label_rid, name, position, rule_text, rule_json, role, created_at, updated_at)
        VALUES ('imp-local', 1, 50, 'Priority', 0, ?, '{}', 'important', 100, 500),
               ('cal-local', 1, 51, 'Calendar', 1, ?, '{}', NULL, 100, 100),
               ('mine', 1, 52, 'Mine', 2, 'from:(@acme.com)', '{}', NULL, 900, 900)
        """, arguments: [DefaultSplits.seed(.important).ruleText, DefaultSplits.seed(.calendar).ruleText])
    try db.execute(sql: """
        INSERT INTO importance_rules (rule_rid, account_id, kind, value, effect, split_id, source, created_at, updated_at)
        VALUES (7, 1, 'sender', 'boss@acme.com', 'important', NULL, 'user', 1, 1),
               (8, 1, 'sender', 'dana@acme.com', 'exempt_from_split', 'cal-local', 'user', 1, 1)
        """)
}

private func syncIDs(_ db: Database) throws -> [String] {
    var out: [String] = []
    out += try Row.fetchAll(db, sql: "SELECT split_id, sync_id FROM splits ORDER BY rowid").map { "split \($0)" }
    out += try Row.fetchAll(db, sql: "SELECT rule_rid, sync_id FROM importance_rules ORDER BY rule_rid").map { "rule \($0)" }
    out += try Row.fetchAll(db, sql: "SELECT * FROM sync_id_renames ORDER BY old_sync_id").map { "rename \($0)" }
    out += try String.fetchAll(db, sql: "SELECT sync_id FROM removed_default_splits ORDER BY sync_id").map { "removed \($0)" }
    return out
}

private func expectFinalSyncIDs(_ db: Database) throws {
    #expect(try String.fetchAll(db, sql: "SELECT sync_id FROM splits ORDER BY rowid") == [importantID, calendarID, "mine"])
    #expect(try String.fetchAll(db, sql: "SELECT sync_id FROM importance_rules ORDER BY rule_rid") == [plainRuleID, exemptionID])
    let renames = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT old_sync_id, new_sync_id FROM sync_id_renames")
        .map { ($0["old_sync_id"] as String, $0["new_sync_id"] as String) })
    #expect(renames == ["imp-local": importantID, "cal-local": calendarID, exemptionBeforeID: exemptionID])
    #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM removed_default_splits") == 0,
            "an account that has its default splits never reports them removed")
}

private func backups(in dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".pre-erase-") }
}

/// Opens the file twice with the real migrator and checks that neither open erases it or changes a sync id
private func openTwiceAndCheck(_ dir: URL, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let location = StoreLocation(directory: dir)
    func check(_ store: MailStore) throws {
        #expect(try store.doctor().appliedMigrations == (1...8).map { "v\($0)" }, sourceLocation: sourceLocation)
        try store.read { db throws in
            #expect(try columns(db, "drafts").isSuperset(of: draftColumns), sourceLocation: sourceLocation)
            #expect(try String.fetchOne(db, sql: "SELECT subject FROM drafts WHERE draft_uuid = 'd1'") == "Hello",
                    sourceLocation: sourceLocation)
            #expect(try String.fetchAll(db, sql: "SELECT kind FROM pending_operations") == ["rename_label"],
                    sourceLocation: sourceLocation)
            #expect(try SchemaV6.needsRebuild(db) == false, sourceLocation: sourceLocation)
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty, sourceLocation: sourceLocation)
            #expect(try SchemaRepair.wasRepaired(db), sourceLocation: sourceLocation)
            try expectFinalSyncIDs(db)
        }
    }
    let first = try openDirectory(dir)
    try check(first)
    let schemaAfterFirst = try first.read(schemaDump)
    let idsAfterFirst = try first.read(syncIDs)
    try first.close()
    #expect(!MailStore.schemaChangeWouldErase(location), sourceLocation: sourceLocation)

    let second = try openDirectory(dir)
    try check(second)
    #expect(try second.read(schemaDump) == schemaAfterFirst, "opening again changes nothing", sourceLocation: sourceLocation)
    #expect(try second.read(syncIDs) == idsAfterFirst, "opening again changes no sync id", sourceLocation: sourceLocation)
    try second.close()
    #expect(!MailStore.schemaChangeWouldErase(location), sourceLocation: sourceLocation)
    #if DEBUG
    #expect(try backups(in: dir).isEmpty, "a repair is not a schema change to erase for", sourceLocation: sourceLocation)
    #endif
}

/// A file as an earlier iPhone build left it: the migrations it registered up to `upTo`, splits and rules written
/// before the sync ids, then a draft and a queued label rename.
private func legacyIPhoneFile(_ dir: URL, upTo: String) throws -> DatabaseQueue {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = try DatabaseQueue(path: StoreLocation(directory: dir).databaseURL.path)
    let legacy = LegacyIOS.migrator()
    try legacy.migrate(file, upTo: "v4")
    try file.write(seedSplitsAndRules)
    try legacy.migrate(file, upTo: upTo)
    try file.write { db in
        try db.execute(sql: "INSERT INTO drafts (draft_uuid, account_id, subject, created_at, updated_at) VALUES ('d1', 1, 'Hello', 1, 1)")
        try db.execute(sql: """
            INSERT INTO pending_operations (op_id, account_id, kind, payload_json, created_at, updated_at)
            VALUES (1, 1, 'rename_label', '{"labelID":"L1"}', 1, 1)
            """)
    }
    return file
}

@Suite struct SchemaRenumberTests {
    @Test func theMigrationsAreRegisteredInOrderThroughV8() {
        #expect(MailStore.migrator().migrations == (1...8).map { "v\($0)" })
    }

    @Test func aFreshStoreRunsEveryMigration() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try store.doctor().appliedMigrations == (1...8).map { "v\($0)" })
        try store.read { db throws in
            #expect(try columns(db, "drafts").isSuperset(of: draftColumns))
            for table in ["splits", "snippets", "importance_rules"] { #expect(try columns(db, table).contains("sync_id")) }
            #expect(try db.tableExists("sync_id_renames") && db.tableExists("removed_default_splits"))
            #expect(try SchemaV6.needsRebuild(db) == false)
        }
        try store.write { db in
            try seedAccount(db)
            #expect(try queueAcceptsRenameLabel(db))
        }
        try store.close()
    }

    @Test func aStoreThatRanOnlyMainsMigrationsUpgradesAndKeepsItsData() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let location = StoreLocation(directory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = try DatabaseQueue(path: location.databaseURL.path)
        try MailStore.migrator().migrate(file, upTo: "v5")
        try file.write { db in
            try seedAccount(db)
            try db.execute(sql: "INSERT INTO drafts (draft_uuid, account_id, subject, synced_digest, created_at, updated_at) VALUES ('d1', 1, 'Hello', 'abc', 1, 1)")
            try db.execute(sql: """
                INSERT INTO pending_operations (op_id, account_id, kind, payload_json, created_at, updated_at)
                VALUES (1, 1, 'create_label', '{"name":"A"}', 1, 1), (2, 1, 'trash', '{}', 1, 1)
                """)
            try db.execute(sql: "UPDATE pending_operations SET depends_on = 1 WHERE op_id = 2")
            try db.execute(sql: """
                INSERT INTO labels (label_rid, account_id, key, kind, name, display_name, position, updated_at)
                VALUES (50, 1, 'oh:split:s1', 'split', 'Mine', 'Mine', 0, 100)
                """)
            try db.execute(sql: """
                INSERT INTO splits (split_id, account_id, label_rid, name, position, rule_text, rule_json, created_at, updated_at)
                VALUES ('s1', 1, 50, 'Mine', 0, 'x', '{}', 100, 100)
                """)
            #expect(try SchemaV6.needsRebuild(db))
        }
        try file.close()

        let store = try openDirectory(dir)
        #expect(try store.doctor().appliedMigrations == (1...8).map { "v\($0)" })
        try store.read { db throws in
            #expect(try String.fetchOne(db, sql: "SELECT subject || synced_digest FROM drafts WHERE draft_uuid = 'd1'") == "Helloabc")
            #expect(try Int.fetchOne(db, sql: "SELECT depends_on FROM pending_operations WHERE op_id = 2") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_operations") == 2)
            #expect(try String.fetchOne(db, sql: "SELECT sync_id FROM splits WHERE split_id = 's1'") == "s1")
            #expect(try SchemaV6.needsRebuild(db) == false)
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try store.close()
    }

    @Test func aStoreThatRanTheOldIPhoneMigrationsIsRepairedAndOpensTwice() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try legacyIPhoneFile(dir, upTo: "v6")
        try file.read { db throws in
            #expect(try !columns(db, "drafts").contains("synced_digest"))
            try expectFinalSyncIDs(db)
        }
        try file.close()
        try openTwiceAndCheck(dir)
    }

    // An old iPhone file that a main build also opened: main added its v5 columns before the repair added v4's, so the
    // drafts columns end in another order than a fresh store's
    @Test func anOldIPhoneStoreThatAMainBuildAlsoOpenedIsNeverErased() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try legacyIPhoneFile(dir, upTo: "v6")
        try file.write { db in try SchemaV5.addMissingColumns(db) }
        try file.close()
        try openTwiceAndCheck(dir)
        let store = try openDirectory(dir)
        try store.read { db throws in
            let order = try db.columns(in: "drafts").map(\.name).filter(draftColumns.contains)
            #expect(order == ["gone_check_json", "gmail_seen_at", "synced_digest"])
            #expect(try MailStore.migrator().hasSchemaChanges(db), "the schema text differs from a fresh store's")
        }
        try store.close()
    }

    // An iPhone file that ran only the queue rebuild as its v4: the merged v5 to v8 run, then the repair adds v4's column
    @Test func anIPhoneStoreWithOnlyTheOldQueueRebuildIsNeverErased() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try legacyIPhoneFile(dir, upTo: "v4")
        try file.read { db throws in
            #expect(try !columns(db, "splits").contains("sync_id"))
            #expect(try !SchemaV6.needsRebuild(db))
        }
        try file.close()
        try openTwiceAndCheck(dir)
        let store = try openDirectory(dir)
        try store.read { db throws in
            let order = try db.columns(in: "drafts").map(\.name).filter(draftColumns.contains)
            #expect(order == ["gone_check_json", "gmail_seen_at", "synced_digest"])
            #expect(try MailStore.migrator().hasSchemaChanges(db), "the schema text differs from a fresh store's")
        }
        try store.close()
    }

    // An old iPhone build marked the account's default splits removed; a main build then added the account again and
    // seeded new ones without shared ids. Running v8 again gives them the shared ids, which are no longer removed
    @Test func aDefaultSplitSeededAgainAfterTheOldIPhoneMarkedItRemovedIsNotReportedRemoved() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = try DatabaseQueue(path: StoreLocation(directory: dir).databaseURL.path)
        let legacy = LegacyIOS.migrator()
        try legacy.migrate(file, upTo: "v4")
        try file.write(seedAccount)
        try legacy.migrate(file, upTo: "v6")
        try file.read { db throws in
            #expect(Set(try String.fetchAll(db, sql: "SELECT sync_id FROM removed_default_splits")) == [importantID, calendarID])
        }
        // What main's account seeding writes: the seed's rule, created with the account, and the split's own id as sync id
        try file.write { db in
            try db.execute(sql: "DELETE FROM accounts WHERE account_id = 1")
            try db.execute(sql: "INSERT INTO accounts (account_id, email, added_at, updated_at) VALUES (2, ?, 300, 300)",
                           arguments: [legacyEmail])
            for seed in DefaultSplits.seeds {
                let splitID = "reseeded-\(seed.kind.rawValue)"
                try db.execute(sql: """
                    INSERT INTO labels (account_id, key, kind, name, display_name, position, updated_at)
                    VALUES (2, ?, 'split', ?, ?, ?, 300)
                    """, arguments: ["oh:split:" + splitID, seed.name, seed.name, seed.position])
                try db.execute(sql: """
                    INSERT INTO splits (split_id, account_id, label_rid, name, position, rule_text, rule_json, role, sync_id,
                                        created_at, updated_at)
                    VALUES (?, 2, ?, ?, ?, ?, '{}', ?, ?, 300, 300)
                    """, arguments: [splitID, db.lastInsertedRowID, seed.name, seed.position, seed.ruleText,
                                     seed.isImportanceSplit ? "important" : nil, splitID])
            }
        }
        try file.close()

        let store = try openDirectory(dir)
        try store.read { db throws in
            #expect(try String.fetchAll(db, sql: "SELECT sync_id FROM splits WHERE account_id = 2 ORDER BY rowid")
                    == [importantID, calendarID])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM removed_default_splits WHERE sync_id IN (?, ?)",
                                     arguments: [importantID, calendarID]) == 0)
        }
        try store.close()
    }

    // A main store at v4 that the old iPhone build then opened: it found "v4" recorded, so it never rebuilt the queue,
    // and recorded its "v5" and "v6". Only the repair after migrate rebuilds the table
    @Test func aMainStoreThatTheOldIPhoneBuildOpenedHasItsQueueRebuiltByTheRepair() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let location = StoreLocation(directory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = try DatabaseQueue(path: location.databaseURL.path)
        let legacy = LegacyIOS.migratorAfterMainV4()
        try legacy.migrate(file, upTo: "v4")
        try legacy.migrate(file)
        try file.write { db in
            try seedAccount(db)
            try db.execute(sql: "INSERT INTO threads (account_id, gmail_thread_id, updated_at) VALUES (1, 't1', 1)")
            try db.execute(sql: """
                INSERT INTO messages (account_id, gmail_message_id, tid, internal_date, updated_at)
                VALUES (1, 'm1', 1, 1, 1), (1, 'm2', 1, 2, 1)
                """)
            try db.execute(sql: """
                INSERT INTO pending_operations (op_id, account_id, kind, payload_json, depends_on, created_at, updated_at)
                VALUES (1, 1, 'modify_labels', '{}', NULL, 1, 1), (2, 1, 'trash', '{}', 1, 1, 1)
                """)
            try db.execute(sql: "INSERT INTO pending_op_messages (mid, op_id) VALUES (1, 1), (2, 1), (2, 2)")
        }
        try file.read { db throws in
            #expect(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
                    == (1...6).map { "v\($0)" })
            #expect(try SchemaV6.needsRebuild(db))
            #expect(try !queueAccepts(db, kind: "rename_label"))
        }
        try file.close()

        func queueRows(_ db: Database) throws -> [String] {
            try Row.fetchAll(db, sql: "SELECT op_id, kind, depends_on FROM pending_operations ORDER BY op_id").map { "op \($0)" }
                + Row.fetchAll(db, sql: "SELECT mid, op_id FROM pending_op_messages ORDER BY op_id, mid").map { "link \($0)" }
        }
        let expectedRows = try DatabaseQueue().write { db -> [String] in
            try db.execute(sql: """
                CREATE TABLE pending_operations (op_id INTEGER, kind TEXT, depends_on INTEGER);
                CREATE TABLE pending_op_messages (mid INTEGER, op_id INTEGER);
                INSERT INTO pending_operations VALUES (1, 'modify_labels', NULL), (2, 'trash', 1);
                INSERT INTO pending_op_messages VALUES (1, 1), (2, 1), (2, 2);
                """)
            return try queueRows(db)
        }

        let first = try openDirectory(dir)
        #expect(try first.doctor().appliedMigrations == (1...8).map { "v\($0)" })
        try first.read { db throws in
            #expect(try queueRows(db) == expectedRows, "every row, dependency and message link is kept")
            #expect(try !SchemaV6.needsRebuild(db))
            #expect(try SchemaRepair.wasRepaired(db))
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try first.write { db throws in
            #expect(try queueAccepts(db, kind: "rename_label"))
            #expect(try queueAccepts(db, kind: "delete_label"))
        }
        #expect(try first.writer.write { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") } == 1,
                "the writer has foreign keys on again after the repair")
        let schemaAfterFirst = try first.read(schemaDump)
        try first.close()
        #expect(!MailStore.schemaChangeWouldErase(location))

        let second = try openDirectory(dir)
        #expect(try second.read(schemaDump) == schemaAfterFirst, "opening again changes nothing")
        #expect(try second.read(queueRows) == expectedRows)
        #expect(try second.read(SchemaRepair.wasRepaired))
        try second.close()
        #if DEBUG
        #expect(try backups(in: dir).isEmpty, "a repaired store is never erased")
        #endif
    }

    @Test func aFreshStoreIsNotMarkedRepaired() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try store.read(SchemaRepair.wasRepaired) == false, "a stale dev schema in a fresh file is still erased")
        try store.close()
    }

    @Test func theQueueRebuildIsSkippedWhenTheTableAlreadyAcceptsTheNewKinds() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator().migrate(queue, upTo: "v5")
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: LegacyIOS.v4)
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try queue.write { db in
            #expect(try !SchemaV6.needsRebuild(db))
            let before = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'pending_operations'")
            try SchemaV6.migrate(db)
            #expect(try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'pending_operations'") == before)
        }
    }

    @Test func theSyncIDAndDefaultSplitStepsRunTwiceWithoutChange() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator().migrate(queue, upTo: "v6")
        try queue.write { db in
            try seedSplitsAndRules(db)
            // A second account whose default splits were deleted before sync ids existed
            try db.execute(sql: "INSERT INTO accounts (account_id, email, added_at, updated_at) VALUES (2, 'other@example.com', 200, 200)")
        }
        try MailStore.migrator().migrate(queue)
        let otherRemoved = DefaultSplits.Kind.allCases.map { DefaultSplits.syncID(accountEmail: "other@example.com", kind: $0) }
        func snapshot(_ db: Database) throws -> [String] {
            var out = [try schemaDump(db)]
            for (table, order) in [("splits", "rowid"), ("importance_rules", "rule_rid"),
                                   ("removed_default_splits", "sync_id"), ("sync_id_renames", "old_sync_id")] {
                out += try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(order)").map { "\(table) \($0)" }
            }
            return out
        }
        let before = try queue.read { db -> [String] in
            #expect(try String.fetchAll(db, sql: "SELECT sync_id FROM splits ORDER BY rowid") == [importantID, calendarID, "mine"])
            #expect(try String.fetchAll(db, sql: "SELECT sync_id FROM importance_rules ORDER BY rule_rid") == [plainRuleID, exemptionID])
            #expect(Set(try String.fetchAll(db, sql: "SELECT sync_id FROM removed_default_splits")) == Set(otherRemoved))
            return try snapshot(db)
        }
        try queue.write { db in
            try SchemaV7.migrate(db)
            try SchemaV8.migrate(db)
            try SchemaV7.migrate(db)
            try SchemaV8.migrate(db)
        }
        #expect(try queue.read(snapshot) == before, "schema and rows are unchanged")
    }
}
