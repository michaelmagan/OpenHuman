import Foundation
import GRDB
import OpenHumanCore

/// Ids that name a split, snippet or importance rule the same way on every device. Row ids are local and never leave
/// the store; these do.
extension MailStore {
    public func splitSyncIDs(account: AccountID) throws -> [SplitID: String] {
        try read { db in
            var out: [SplitID: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT split_id, sync_id FROM splits WHERE account_id = ? AND sync_id IS NOT NULL",
                                        arguments: [account.rawValue]) {
                out[SplitID(row["split_id"] as String)] = row["sync_id"] as String
            }
            return out
        }
    }

    public func splitID(syncID: String) throws -> SplitID? {
        try read { db in
            try String.fetchOne(db, sql: "SELECT split_id FROM splits WHERE sync_id = ?", arguments: [syncID]).map { SplitID($0) }
        }
    }

    /// Snippet id to sync id, for every snippet.
    public func snippetSyncIDs() throws -> [String: String] {
        try read { db in
            var out: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT snippet_id, sync_id FROM snippets WHERE sync_id IS NOT NULL") {
                out[row["snippet_id"] as String] = row["sync_id"] as String
            }
            return out
        }
    }

    public func snippetID(syncID: String) throws -> String? {
        try read { db in try String.fetchOne(db, sql: "SELECT snippet_id FROM snippets WHERE sync_id = ?", arguments: [syncID]) }
    }

    public func importanceRuleSyncIDs(account: AccountID?) throws -> [ImportanceRuleID: String] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT rule_rid, sync_id FROM importance_rules
                WHERE sync_id IS NOT NULL AND (?1 IS NULL OR account_id = ?1 OR account_id IS NULL)
                """, arguments: [account?.rawValue])
            var out: [ImportanceRuleID: String] = [:]
            for row in rows { out[ImportanceRuleID(rawValue: row["rule_rid"] as Int64)] = row["sync_id"] as String }
            return out
        }
    }

    public func importanceRuleID(syncID: String) throws -> ImportanceRuleID? {
        try read { db in
            try Int64.fetchOne(db, sql: "SELECT rule_rid FROM importance_rules WHERE sync_id = ?", arguments: [syncID])
                .map { ImportanceRuleID(rawValue: $0) }
        }
    }

    /// Adds a rule that arrived from another device under the id it has there. When an equal rule exists locally, that
    /// rule stays and its id is returned in the receipt, as for `addImportanceRule`; the caller reads the local id.
    public func addImportanceRule(_ definition: ImportanceRuleDefinition, syncID: String) throws -> ImportanceRuleReceipt {
        try write { db in try ImportanceRuleWriter.add(definition, syncID: syncID, in: db) }
    }

    /// Gives a rule the id another device already uses for an equal rule, so a delete on either device reaches the
    /// other. Throws `StoreError.conflict` when another rule already holds `syncID`.
    public func setImportanceRuleSyncID(_ id: ImportanceRuleID, to syncID: String) throws {
        try write { db in
            if let holder = try Int64.fetchOne(db, sql: "SELECT rule_rid FROM importance_rules WHERE sync_id = ?",
                                               arguments: [syncID]) {
                if holder == id.rawValue { return }
                throw StoreError.conflict("another rule already has sync id \(syncID)")
            }
            try db.execute(sql: "UPDATE importance_rules SET sync_id = ? WHERE rule_rid = ?", arguments: [syncID, id.rawValue])
            if db.changesCount == 0 { throw StoreError.notFound("importance rule \(id.rawValue)") }
        }
    }

    /// True when `syncID` was the sync id of a split or rule that this store renamed (schema v6). The old id going away
    /// is not a deletion: another device may still hold the item under it.
    public func isRenamedSyncID(_ syncID: String) throws -> Bool {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT 1 FROM sync_id_renames WHERE old_sync_id = ?", arguments: [syncID]) != nil
        }
    }

    /// True when the account a default split's shared id belongs to no longer has that default split here: it was
    /// deleted, or changed beyond recognition, before sync existed. The copy another device seeds is not created here.
    public func isRemovedDefaultSplit(syncID: String) throws -> Bool {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT 1 FROM removed_default_splits WHERE sync_id = ?", arguments: [syncID]) != nil
        }
    }

    /// Records that the account a default split's shared id belongs to no longer has that split, as when it is deleted
    /// here. Used when another device reports the removal and this device holds no copy of the split.
    public func markRemovedDefaultSplit(syncID: String) throws {
        try write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO removed_default_splits (sync_id) VALUES (?)", arguments: [syncID])
        }
    }

    /// When the split, snippet or importance rule with this sync id last changed here; nil when there is none
    public func updatedAt(splitSyncID syncID: String) throws -> Date? {
        try updatedAt(table: "splits", syncID: syncID)
    }

    public func updatedAt(snippetSyncID syncID: String) throws -> Date? {
        try updatedAt(table: "snippets", syncID: syncID)
    }

    public func updatedAt(importanceRuleSyncID syncID: String) throws -> Date? {
        try updatedAt(table: "importance_rules", syncID: syncID)
    }

    /// When a setting kept in the store last changed; nil when it is not set
    public func settingUpdatedAt(key: String, scope: SettingScope) throws -> Date? {
        try read { db in
            try Int64.fetchOne(db, sql: "SELECT updated_at FROM settings WHERE scope = ? AND key = ?",
                               arguments: [Self.scopeString(scope), key])
                .map { Date(timeIntervalSince1970: Double($0) / 1000) }
        }
    }

    private func updatedAt(table: String, syncID: String) throws -> Date? {
        try read { db in
            try Int64.fetchOne(db, sql: "SELECT updated_at FROM \(table) WHERE sync_id = ?", arguments: [syncID])
                .map { Date(timeIntervalSince1970: Double($0) / 1000) }
        }
    }

    /// One value per account, keyed by lowercased address, that differs after the account was removed and added again
    /// (row ids can be reused; the time it was added cannot).
    public func accountInstances() throws -> [String: String] {
        try read { db in
            var out: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT account_id, email, added_at FROM accounts") {
                let email = (row["email"] as String).lowercased()
                out[email] = "\(row["account_id"] as Int64):\(row["added_at"] as Int64)"
            }
            return out
        }
    }

    /// Changes whenever a split, snippet, importance rule, account or setting may have changed. A sync service watches it
    /// to know when to look for local edits; it says nothing about what changed. It reads only these tables, so mail
    /// sync writes elsewhere do not wake it.
    public func observeSyncedState() -> StoreObservation<SyncedStateStamp> {
        observe { db in
            func stamp(_ table: String, _ column: String) throws -> String {
                guard let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, COALESCE(MAX(\(column)), 0) AS m FROM \(table)")
                else { return "0:0" }
                let count: Int64 = row["n"]
                let newest: Int64 = row["m"]
                return "\(count):\(newest)"
            }
            return SyncedStateStamp(parts: [try stamp("splits", "updated_at"), try stamp("snippets", "updated_at"),
                                            try stamp("importance_rules", "updated_at"), try stamp("accounts", "added_at"),
                                            try stamp("settings", "updated_at")])
        }
    }
}

/// Opaque value that differs after a change to synced local state
public struct SyncedStateStamp: Hashable, Sendable {
    public let parts: [String]
}
