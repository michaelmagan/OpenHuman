import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct SchemaV6MigrationTests {
    private let important = DefaultSplits.seed(.important)
    private let calendar = DefaultSplits.seed(.calendar)

    /// A version-5 database whose account was seeded with random split ids: the Important split was renamed by the
    /// user, the Calendar split is untouched, a later split reuses the Calendar rule, and an exemption names Calendar.
    private func versionFiveDatabase() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try MailStore.migrator().migrate(queue, upTo: "v5")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO accounts (account_id, email, added_at, updated_at) VALUES (1, 'Me@Example.com', 100, 100)")
            try db.execute(sql: """
                INSERT INTO labels (label_rid, account_id, key, kind, name, display_name, position, updated_at)
                VALUES (50, 1, 'oh:split:imp-local', 'split', 'Priority', 'Priority', 0, 100),
                       (51, 1, 'oh:split:cal-local', 'split', 'Calendar', 'Calendar', 1, 100),
                       (52, 1, 'oh:split:cal-later', 'split', 'Meetings', 'Meetings', 2, 900)
                """)
            try db.execute(sql: """
                INSERT INTO splits (split_id, account_id, label_rid, name, position, rule_text, rule_json, role, sync_id,
                                    created_at, updated_at)
                VALUES ('imp-local', 1, 50, 'Priority', 0, ?, '{}', 'important', 'imp-local', 100, 500),
                       ('cal-local', 1, 51, 'Calendar', 1, ?, '{}', NULL, 'cal-local', 100, 100),
                       ('cal-later', 1, 52, 'Meetings', 2, ?, '{}', NULL, 'cal-later', 900, 900)
                """, arguments: [important.ruleText, calendar.ruleText, calendar.ruleText])
            let v5ID = ImportanceRuleSyncID.make(accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com",
                                                 effect: "exempt_from_split", splitSyncID: "cal-local", source: "user")
            try db.execute(sql: """
                INSERT INTO importance_rules (rule_rid, account_id, kind, value, effect, split_id, source, sync_id, created_at, updated_at)
                VALUES (7, 1, 'sender', 'dana@acme.com', 'exempt_from_split', 'cal-local', 'user', ?, 1, 1),
                       (8, 1, 'sender', 'lee@acme.com', 'exempt_from_split', 'cal-local', 'user', 'from-elsewhere', 1, 1)
                """, arguments: [v5ID])
        }
        return queue
    }

    private func splitRows(_ queue: DatabaseQueue) throws -> [[String]] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT rowid, split_id, name, position, enabled, sync_id FROM splits ORDER BY rowid")
                .map { row in row.columnNames.map { "\(row[$0] as DatabaseValue)" } }
        }
    }

    @Test func defaultSplitsTakeTheSharedIdAndKeepTheUsersEdits() throws {
        let queue = try versionFiveDatabase()
        let before = try splitRows(queue)
        try MailStore.migrator().migrate(queue)
        let importantID = DefaultSplits.syncID(accountEmail: "me@example.com", kind: .important)
        let calendarID = DefaultSplits.syncID(accountEmail: "me@example.com", kind: .calendar)
        try queue.read { db in
            let ids = try Row.fetchAll(db, sql: "SELECT split_id, name, sync_id FROM splits ORDER BY rowid")
            #expect(ids.map { $0["split_id"] as String } == ["imp-local", "cal-local", "cal-later"], "local ids stay")
            #expect(ids.map { $0["name"] as String } == ["Priority", "Calendar", "Meetings"], "a renamed default keeps its name")
            #expect(ids.map { $0["sync_id"] as String } == [importantID, calendarID, "cal-later"],
                    "only the splits made with the account are renamed")
            let rules = try Row.fetchAll(db, sql: "SELECT rule_rid, sync_id FROM importance_rules ORDER BY rule_rid")
            #expect(rules[0]["sync_id"] as String == ImportanceRuleSyncID.make(
                accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com", effect: "exempt_from_split",
                splitSyncID: calendarID, source: "user"), "an exemption's content id follows the split's sync id")
            #expect(rules[1]["sync_id"] as String == "from-elsewhere", "an id that was not derived here stays")
            let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            #expect(violations.isEmpty)
        }
        #expect(before.count == 3)

        let once = try splitRows(queue)
        try queue.write { db in try SchemaV6.migrate(db) }
        #expect(try splitRows(queue) == once, "running it again changes nothing")
    }

    @Test func renamedIdsAndMissingDefaultSplitsAreRecorded() throws {
        let queue = try versionFiveDatabase()
        // A second account whose default splits are gone (deleted before sync existed)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO accounts (account_id, email, added_at, updated_at) VALUES (2, 'other@example.com', 200, 200)")
        }
        try MailStore.migrator().migrate(queue)
        let importantID = DefaultSplits.syncID(accountEmail: "me@example.com", kind: .important)
        let calendarID = DefaultSplits.syncID(accountEmail: "me@example.com", kind: .calendar)
        try queue.read { db in
            let renames = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT old_sync_id, new_sync_id FROM sync_id_renames")
                .map { ($0["old_sync_id"] as String, $0["new_sync_id"] as String) })
            #expect(renames["imp-local"] == importantID)
            #expect(renames["cal-local"] == calendarID)
            let oldRule = ImportanceRuleSyncID.make(accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com",
                                                    effect: "exempt_from_split", splitSyncID: "cal-local", source: "user")
            #expect(renames[oldRule] != nil, "a renamed exemption's old id is recorded")
            #expect(renames["from-elsewhere"] == nil && renames["cal-later"] == nil, "ids that stay are not recorded")
            let removed = Set(try String.fetchAll(db, sql: "SELECT sync_id FROM removed_default_splits"))
            #expect(removed == [DefaultSplits.syncID(accountEmail: "other@example.com", kind: .important),
                                DefaultSplits.syncID(accountEmail: "other@example.com", kind: .calendar)])
        }
        try queue.write { db in try SchemaV6.migrate(db) }
        try queue.read { db in
            let removedCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM removed_default_splits")
            #expect(removedCount == 2, "running it again changes nothing")
        }
    }

    @Test func aDeletedDefaultSplitIsRememberedUntilTheAccountIsAddedAgain() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let calendarID = DefaultSplits.syncID(accountEmail: "me@example.com", kind: .calendar)
        let importantID = DefaultSplits.syncID(accountEmail: "me@example.com", kind: .important)
        let calendar = try #require(try store.splits(account: account).first { $0.name == "Calendar" })
        let other = try store.upsertSplit(account: account, id: nil, name: "Team", ruleText: "from:team@acme.com", position: nil,
                                          enabled: true)
        try store.deleteSplit(calendar.id)
        try store.deleteSplit(other)
        #expect(try store.isRemovedDefaultSplit(syncID: calendarID))
        #expect(try !store.isRemovedDefaultSplit(syncID: importantID))
        #expect(try !store.isRenamedSyncID(calendarID))

        try store.removeAccountData(account) { _ in }
        _ = try store.addAccount(email: "me@example.com", displayName: nil, scopes: [])
        #expect(try !store.isRemovedDefaultSplit(syncID: calendarID), "the account added again starts with its defaults")
    }

    @Test func aNewAccountSeedsTheSameIdsOnEveryDevice() throws {
        let (first, a1) = try OpenHumanStoreTesting.storeWithAccount(email: "Me@Example.com")
        let (second, a2) = try OpenHumanStoreTesting.storeWithAccount(email: "me@example.com")
        func idsByName(_ store: MailStore, _ account: AccountID) throws -> [String: String] {
            let ids = try store.splitSyncIDs(account: account)
            return Dictionary(uniqueKeysWithValues: try store.splits(account: account).map { ($0.name, ids[$0.id] ?? "") })
        }
        let one = try idsByName(first, a1)
        #expect(one == (try idsByName(second, a2)))
        #expect(one["Important"] == DefaultSplits.syncID(accountEmail: "me@example.com", kind: .important))
        #expect(one["Calendar"] == DefaultSplits.syncID(accountEmail: "me@example.com", kind: .calendar))
        let local = try #require(try first.splits(account: a1).first { $0.name == "Calendar" })
        #expect(local.id.rawValue != one["Calendar"], "the local id stays random")
    }

    @Test func anExemptionIsNamedByTheSplitsSyncID() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let calendarSplit = try #require(try store.splits(account: account).first { $0.name == "Calendar" })
        let receipt = try store.addImportanceRule(ImportanceRuleDefinition(accountID: account, kind: .sender, value: "dana@acme.com",
                                                                            effect: .exemptFromSplit, splitID: calendarSplit.id))
        let rule = try #require(receipt.ruleIDs.first)
        #expect(try store.importanceRuleSyncIDs(account: account)[rule] == ImportanceRuleSyncID.make(
            accountEmail: "me@example.com", kind: "sender", value: "dana@acme.com", effect: "exempt_from_split",
            splitSyncID: DefaultSplits.syncID(accountEmail: "me@example.com", kind: .calendar), source: "user"))
    }

    @Test func aRuleCanTakeTheIdAnotherDeviceUsesAndNoTwoRulesShareOne() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let first = try #require(try store.addImportanceRule(.init(accountID: account, kind: .keyword, value: "invoice",
                                                                    effect: .important)).ruleIDs.first)
        let second = try #require(try store.addImportanceRule(.init(accountID: account, kind: .keyword, value: "receipt",
                                                                     effect: .important)).ruleIDs.first)
        try store.setImportanceRuleSyncID(first, to: "remote-id")
        #expect(try store.importanceRuleID(syncID: "remote-id") == first)
        try store.setImportanceRuleSyncID(first, to: "remote-id")
        #expect(throws: StoreError.self) { try store.setImportanceRuleSyncID(second, to: "remote-id") }
    }

    @Test func anAccountAddedAgainIsANewInstance() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        // The row id can come back after a removal; the time it was added cannot
        try store.write { db in try db.execute(sql: "UPDATE accounts SET added_at = 1") }
        let before = try #require(try store.accountInstances()["me@example.com"])
        try store.removeAccountData(account) { _ in }
        #expect(try store.accountInstances()["me@example.com"] == nil)
        _ = try store.addAccount(email: "me@example.com", displayName: nil, scopes: [])
        #expect(try store.accountInstances()["me@example.com"] != before)
    }
}
