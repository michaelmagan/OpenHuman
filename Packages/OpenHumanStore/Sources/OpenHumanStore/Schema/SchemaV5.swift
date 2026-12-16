import Foundation
import GRDB
import OpenHumanCore

/// Stable ids that mean the same record on every device. Additive: new nullable columns, unique indexes, and a
/// backfill. No row is rewritten except to fill the new column, so no rowid changes. Every step checks before it acts,
/// so running the migration twice changes nothing.
enum SchemaV5 {
    // Splits and snippets already have a UUID primary key; their sync id is that UUID. A trigger gives rows
    // inserted later the same value without every insert site having to remember it.
    static let sql = #"""
CREATE UNIQUE INDEX IF NOT EXISTS splits_sync_id ON splits (sync_id);
CREATE UNIQUE INDEX IF NOT EXISTS snippets_sync_id ON snippets (sync_id);
CREATE UNIQUE INDEX IF NOT EXISTS importance_rules_sync_id ON importance_rules (sync_id);
CREATE TRIGGER IF NOT EXISTS splits_sync_id_ai AFTER INSERT ON splits WHEN NEW.sync_id IS NULL BEGIN
  UPDATE splits SET sync_id = NEW.split_id WHERE split_id = NEW.split_id;
END;
CREATE TRIGGER IF NOT EXISTS snippets_sync_id_ai AFTER INSERT ON snippets WHEN NEW.sync_id IS NULL BEGIN
  UPDATE snippets SET sync_id = NEW.snippet_id WHERE snippet_id = NEW.snippet_id;
END;
"""#

    static func migrate(_ db: Database) throws {
        for table in ["splits", "snippets", "importance_rules"] {
            let has = try db.columns(in: table).contains { $0.name == "sync_id" }
            if !has { try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN sync_id TEXT") }
        }
        try db.execute(sql: "UPDATE splits SET sync_id = split_id WHERE sync_id IS NULL")
        try db.execute(sql: "UPDATE snippets SET sync_id = snippet_id WHERE sync_id IS NULL")
        try backfillImportanceRules(db)
        try db.execute(sql: sql)
    }

    // The id comes from the rule's content, so the same rule created on two devices gets the same id. A rule whose
    // content id is taken already (an older rule was edited into this content and kept its id) gets a random one.
    private static func backfillImportanceRules(_ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT r.rule_rid, r.kind, r.value, r.effect, r.split_id, r.source, a.email AS account_email
            FROM importance_rules r LEFT JOIN accounts a ON a.account_id = r.account_id
            WHERE r.sync_id IS NULL ORDER BY r.rule_rid
            """)
        var taken = Set(try String.fetchAll(db, sql: "SELECT sync_id FROM importance_rules WHERE sync_id IS NOT NULL"))
        for row in rows {
            var id = ImportanceRuleSyncID.make(accountEmail: row["account_email"], kind: row["kind"], value: row["value"],
                                               effect: row["effect"], splitSyncID: row["split_id"], source: row["source"])
            if !taken.insert(id).inserted {
                id = UUID().uuidString
                taken.insert(id)
            }
            try db.execute(sql: "UPDATE importance_rules SET sync_id = ? WHERE rule_rid = ?", arguments: [id, row["rule_rid"] as Int64])
        }
    }
}
