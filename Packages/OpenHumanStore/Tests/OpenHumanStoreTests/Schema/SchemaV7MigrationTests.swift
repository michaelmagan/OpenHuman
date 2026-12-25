import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct SchemaV7MigrationTests {
    /// A version-4 database with two accounts, a split, a snippet and a handful of importance rules.
    private func versionFourDatabase() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try MailStore.migrator().migrate(queue, upTo: "v6")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO accounts (account_id, email, added_at, updated_at)
                VALUES (1, 'Me@Example.com', 1, 1), (2, 'other@example.com', 1, 1)
                """)
            try db.execute(sql: """
                INSERT INTO labels (label_rid, account_id, key, kind, name, display_name, position, updated_at)
                VALUES (50, 1, 'oh:split:split-a', 'split', 'Clients', 'Clients', 0, 1)
                """)
            try db.execute(sql: """
                INSERT INTO splits (split_id, account_id, label_rid, name, position, rule_text, rule_json, created_at, updated_at)
                VALUES ('split-a', 1, 50, 'Clients', 0, 'from:(@acme.com)', '{}', 1, 1)
                """)
            try db.execute(sql: """
                INSERT INTO snippets (snippet_id, name, body_html, created_at, updated_at)
                VALUES ('snippet-a', 'Intro', '<p>Hi</p>', 1, 1)
                """)
            try db.execute(sql: """
                INSERT INTO importance_rules (rule_rid, account_id, kind, value, effect, split_id, source, created_at, updated_at)
                VALUES (7, 1, 'sender', 'dana@acme.com', 'important', NULL, 'user', 1, 1),
                       (9, NULL, 'domain', 'acme.com', 'never_important', NULL, 'user', 2, 2),
                       (12, 1, 'sender', 'dana@acme.com', 'exempt_from_split', 'split-a', 'user', 3, 3),
                       (15, 2, 'sender', 'dana@acme.com', 'important', NULL, 'ai', 4, 4)
                """)
        }
        return queue
    }

    private func rows(_ db: Database, _ sql: String) throws -> [[String]] {
        try Row.fetchAll(db, sql: sql).map { row in row.columnNames.map { name in "\(row[name] as DatabaseValue)" } }
    }

    @Test func migrationBackfillsEveryRowAndKeepsRowids() throws {
        let queue = try versionFourDatabase()
        let before = try queue.read { db in
            try (rows(db, "SELECT rule_rid, account_id, kind, value, effect, split_id, source, created_at, updated_at FROM importance_rules ORDER BY rule_rid"),
                 rows(db, "SELECT rowid, split_id, name FROM splits"),
                 rows(db, "SELECT rowid, snippet_id, name FROM snippets"))
        }
        try MailStore.migrator().migrate(queue)
        try queue.read { db in
            let after = try (rows(db, "SELECT rule_rid, account_id, kind, value, effect, split_id, source, created_at, updated_at FROM importance_rules ORDER BY rule_rid"),
                             rows(db, "SELECT rowid, split_id, name FROM splits"),
                             rows(db, "SELECT rowid, snippet_id, name FROM snippets"))
            #expect(after.0 == before.0 && after.1 == before.1 && after.2 == before.2, "no existing column or rowid changes")
            #expect(try String.fetchOne(db, sql: "SELECT sync_id FROM splits") == "split-a")
            #expect(try String.fetchOne(db, sql: "SELECT sync_id FROM snippets") == "snippet-a")
            let ids = try Row.fetchAll(db, sql: "SELECT rule_rid, sync_id FROM importance_rules ORDER BY rule_rid")
            #expect(ids.map { $0["rule_rid"] as Int64 } == [7, 9, 12, 15])
            let syncIDs = ids.map { $0["sync_id"] as String? }
            #expect(!syncIDs.contains(nil) && Set(syncIDs.compactMap { $0 }).count == 4, "four distinct ids")
            #expect(ids[0]["sync_id"] as String? == ImportanceRuleSyncID.make(
                accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com", effect: "important",
                splitSyncID: nil, source: "user"), "the account email is matched without case")
            #expect(ids[1]["sync_id"] as String? == ImportanceRuleSyncID.make(
                accountEmail: nil, kind: "domain", value: "acme.com", effect: "never_important", splitSyncID: nil, source: "user"))
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            #expect(try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok")
        }
    }

    @Test func runningTheMigrationAgainChangesNothing() throws {
        let queue = try versionFourDatabase()
        try MailStore.migrator().migrate(queue)
        let sql = "SELECT 'r', rule_rid, sync_id FROM importance_rules UNION ALL SELECT 's', rowid, sync_id FROM splits "
            + "UNION ALL SELECT 'n', rowid, sync_id FROM snippets ORDER BY 1, 2"
        let once = try queue.read { try rows($0, sql) }
        try queue.write { db in try SchemaV7.migrate(db) }
        try MailStore.migrator().migrate(queue)
        let twice = try queue.read { try rows($0, sql) }
        #expect(once == twice && once.count == 6)
    }

    @Test func theCommittedVersionOneFixtureMigratesWithIdsOnItsRows() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/schema/schema-v1.sqlite")
        let dir = tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: dir.appendingPathComponent("mail.sqlite"))
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _) = try openTemp(dir: dir)
        let missing = try store.read { db in
            try Int.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM snippets WHERE sync_id IS NULL) + (SELECT count(*) FROM splits WHERE sync_id IS NULL)
                     + (SELECT count(*) FROM importance_rules WHERE sync_id IS NULL)
                """)
        }
        #expect(missing == 0)
        #expect(try store.snippetSyncIDs()["fixture-snippet-1"] == "fixture-snippet-1")
        try store.close()
    }

    @Test func aRuleWhoseContentIdIsTakenGetsARandomId() throws {
        let queue = try versionFourDatabase()
        try queue.write { db in
            // An older rule that was edited into another rule's content keeps its id; here the id is already used
            try db.execute(sql: "ALTER TABLE importance_rules ADD COLUMN sync_id TEXT")
            let clash = ImportanceRuleSyncID.make(accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com",
                                                  effect: "important", splitSyncID: nil, source: "user")
            try db.execute(sql: "UPDATE importance_rules SET sync_id = ? WHERE rule_rid = 9", arguments: [clash])
        }
        // Debug builds erase a database whose schema differs from the applied migrations; this one was altered by hand
        var migrator = MailStore.migrator()
        migrator.eraseDatabaseOnSchemaChange = false
        try migrator.migrate(queue)
        try queue.read { db in
            let ids = try String.fetchAll(db, sql: "SELECT sync_id FROM importance_rules WHERE rule_rid = 7")
            #expect(ids.count == 1 && UUID(uuidString: ids[0]) != nil)
            #expect(try Int.fetchOne(db, sql: "SELECT count(DISTINCT sync_id) FROM importance_rules") == 4)
        }
    }

    @Test func newRowsGetIds() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let split = try store.upsertSplit(account: account, id: nil, name: "Clients", ruleText: "from:(@acme.com)",
                                          position: nil, enabled: true)
        try store.upsertSnippet(SnippetItem(id: "s1", accountID: nil, name: "Intro", shortcut: "intro", subject: nil,
                                            bodyHTML: "<p>Hi</p>", variables: [], useCount: 0))
        let receipt = try store.addImportanceRule(ImportanceRuleDefinition(accountID: account, kind: .sender, value: "Dana@Acme.com",
                                                                           effect: .important))
        #expect(try store.splitSyncIDs(account: account)[split] == split.rawValue)
        #expect(try store.snippetSyncIDs()["s1"] == "s1")
        let rule = try #require(receipt.ruleIDs.first)
        #expect(try store.importanceRuleSyncIDs(account: account)[rule] == ImportanceRuleSyncID.make(
            accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com", effect: "important", splitSyncID: nil,
            source: "user"), "the id is over the normalised value")
        #expect(try store.splitID(syncID: split.rawValue) == split && store.snippetID(syncID: "s1") == "s1")
        #expect(try store.importanceRuleID(syncID: store.importanceRuleSyncIDs(account: nil)[rule] ?? "") == rule)
    }

    @Test func theSameRuleOnTwoStoresGetsTheSameId() throws {
        let definition = { (account: AccountID) in
            ImportanceRuleDefinition(accountID: account, kind: .domain, value: "acme.com", effect: .neverImportant)
        }
        let (first, a1) = try OpenHumanStoreTesting.storeWithAccount(email: "me@example.com")
        let (second, a2) = try OpenHumanStoreTesting.storeWithAccount(email: "ME@example.com")
        // a second account on the other store shifts its row ids away from the first store's
        _ = try second.addAccount(email: "extra@example.com", displayName: nil, scopes: [])
        let r1 = try #require(try first.addImportanceRule(definition(a1)).ruleIDs.first)
        _ = try second.addImportanceRule(ImportanceRuleDefinition(accountID: a2, kind: .sender, value: "x@y.example", effect: .important))
        let r2 = try #require(try second.addImportanceRule(definition(a2)).ruleIDs.first)
        #expect(r1 != r2)
        let id1 = try #require(try first.importanceRuleSyncIDs(account: a1)[r1])
        let id2 = try #require(try second.importanceRuleSyncIDs(account: a2)[r2])
        #expect(id1 == id2)
        let other = try #require(try first.addImportanceRule(.init(accountID: a1, kind: .domain, value: "acme.org", effect: .neverImportant)).ruleIDs.first)
        #expect(try first.importanceRuleSyncIDs(account: a1)[other] != id1, "different content, different id")
    }

    @Test func anEditKeepsTheIdAndAnEqualNewRuleThenGetsADifferentOne() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let original = ImportanceRuleDefinition(accountID: account, kind: .sender, value: "dana@acme.com", effect: .important)
        let id = try #require(try store.addImportanceRule(original).ruleIDs.first)
        let before = try #require(try store.importanceRuleSyncIDs(account: account)[id])
        _ = try store.updateImportanceRule(id, to: .init(accountID: account, kind: .sender, value: "lee@acme.com", effect: .neverImportant))
        #expect(try store.importanceRuleSyncIDs(account: account)[id] == before, "an edit keeps the id")
        let again = try #require(try store.addImportanceRule(original).ruleIDs.first)
        let fresh = try #require(try store.importanceRuleSyncIDs(account: account)[again])
        #expect(again != id && fresh != before, "the id the old content derived is held by the edited rule")
        #expect(UUID(uuidString: fresh) != nil)
    }

    @Test func aRuleAddedUnderAnIdKeepsIt() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let remote = "11111111-2222-4333-8444-555555555555"
        let rule = try #require(try store.addImportanceRule(
            .init(accountID: account, kind: .keyword, value: "invoice", effect: .important), syncID: remote).ruleIDs.first)
        #expect(try store.importanceRuleSyncIDs(account: account)[rule] == remote)
        #expect(try store.importanceRuleID(syncID: remote) == rule)
    }
}
