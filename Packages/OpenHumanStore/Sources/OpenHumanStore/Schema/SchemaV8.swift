import Foundation
import GRDB
import OpenHumanCore

/// The splits an account started with get the sync id every device derives for them (`DefaultSplits`), and the
/// exemptions that name such a split get the rule id derived from that sync id. No rowid or local split id changes.
/// Every step checks before it acts, so running it twice changes nothing.
///
/// Until this version a default split's sync id was its random local id, which no other device shares. A default split
/// the user renamed, moved or turned off keeps those edits; only its identity changes. A split whose rule was changed
/// is not recognised as a default split and keeps its id.
///
/// Two small tables keep what sync must know afterwards:
/// - `sync_id_renames`: every sync id changed here, so the old id going away is never taken for a deletion
/// - `removed_default_splits`: the default splits an account no longer has (deleted, or changed beyond recognition
///   before sync existed). The copy another device seeds under the shared id is not created here.
enum SchemaV8 {
    static let sql = """
CREATE TABLE IF NOT EXISTS sync_id_renames (old_sync_id TEXT PRIMARY KEY, new_sync_id TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS removed_default_splits (sync_id TEXT PRIMARY KEY);
"""

    static func migrate(_ db: Database) throws {
        try db.execute(sql: sql)
        try identifyDefaultSplits(db)
        try renameExemptionRules(db)
    }

    private static func recordRename(_ db: Database, from old: String, to new: String) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO sync_id_renames (old_sync_id, new_sync_id) VALUES (?, ?)",
                       arguments: [old, new])
    }

    // A default split is the oldest split of the account with the seed's rule, created in the same write as the account
    private static func identifyDefaultSplits(_ db: Database) throws {
        let accounts = try Row.fetchAll(db, sql: "SELECT account_id, email, added_at FROM accounts ORDER BY account_id")
        for account in accounts {
            let id: Int64 = account["account_id"]
            let email: String = account["email"]
            let addedAt: Int64 = account["added_at"]
            for seed in DefaultSplits.seeds {
                let target = DefaultSplits.syncID(accountEmail: email, kind: seed.kind)
                if try Int.fetchOne(db, sql: "SELECT 1 FROM splits WHERE sync_id = ?", arguments: [target]) != nil { continue }
                guard let split = try String.fetchOne(db, sql: """
                    SELECT split_id FROM splits
                    WHERE account_id = ? AND rule_text = ? AND created_at = ? AND sync_id = split_id
                    ORDER BY rowid LIMIT 1
                    """, arguments: [id, seed.ruleText, addedAt]) else {
                    try db.execute(sql: "INSERT OR IGNORE INTO removed_default_splits (sync_id) VALUES (?)", arguments: [target])
                    continue
                }
                try recordRename(db, from: split, to: target)
                try db.execute(sql: "UPDATE splits SET sync_id = ? WHERE split_id = ?", arguments: [target, split])
                // Why: an earlier run may have marked this split removed before a build without sync ids seeded it again
                try db.execute(sql: "DELETE FROM removed_default_splits WHERE sync_id = ?", arguments: [target])
            }
        }
    }

    // Only ids that version 7 derived from content are recomputed; an id that is not the old content id (a random one,
    // or one that came from another device) stays
    private static func renameExemptionRules(_ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT r.rule_rid, r.kind, r.value, r.effect, r.split_id, r.source, r.sync_id, a.email AS account_email,
                   s.sync_id AS split_sync_id
            FROM importance_rules r
            JOIN splits s ON s.split_id = r.split_id
            LEFT JOIN accounts a ON a.account_id = r.account_id
            WHERE r.split_id IS NOT NULL AND s.sync_id IS NOT NULL AND s.sync_id <> s.split_id
            ORDER BY r.rule_rid
            """)
        for row in rows {
            let email: String? = row["account_email"]
            let kind: String = row["kind"]
            let value: String = row["value"]
            let effect: String = row["effect"]
            let source: String = row["source"]
            let localSplit: String = row["split_id"]
            let splitSync: String = row["split_sync_id"]
            let old = ImportanceRuleSyncID.make(accountEmail: email, kind: kind, value: value, effect: effect,
                                                splitSyncID: localSplit, source: source)
            guard (row["sync_id"] as String?) == old else { continue }
            let new = ImportanceRuleSyncID.make(accountEmail: email, kind: kind, value: value, effect: effect,
                                                splitSyncID: splitSync, source: source)
            if try Int.fetchOne(db, sql: "SELECT 1 FROM importance_rules WHERE sync_id = ?", arguments: [new]) != nil { continue }
            try recordRename(db, from: old, to: new)
            try db.execute(sql: "UPDATE importance_rules SET sync_id = ? WHERE rule_rid = ?",
                           arguments: [new, row["rule_rid"] as Int64])
        }
    }
}
