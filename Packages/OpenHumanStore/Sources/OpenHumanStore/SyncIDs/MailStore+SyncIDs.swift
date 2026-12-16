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
}
