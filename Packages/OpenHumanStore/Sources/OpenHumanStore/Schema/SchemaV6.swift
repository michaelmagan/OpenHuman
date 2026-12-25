import GRDB
import OpenHumanCore

enum SchemaV6 {
    // The queue's kind list is a CHECK, which SQLite cannot widen in place: the table is rebuilt with the same columns
    // and rows, and rename_label and delete_label added. Foreign keys are off while a migration runs, so the tables
    // that reference pending_operations (pending_op_messages, depends_on) keep their rows.
    //
    // Why: an earlier iOS build registered this rebuild as "v4"; a store that ran it skips this version, and a store
    // that did not (main's own v4 is the drafts column) runs it here. The rebuild is skipped when the table already
    // accepts the new kinds, so both orders end in the same table
    static let sql = #"""
DROP TABLE IF EXISTS pending_operations_v6;
CREATE TABLE pending_operations_v6 (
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
INSERT INTO pending_operations_v6 (op_id, account_id, kind, payload_json, status, attempts, not_before, next_retry_at,
                                   depends_on, coalesce_key, origin, claimed_by, claimed_at, last_error_code,
                                   last_error_message, created_at, updated_at)
  SELECT op_id, account_id, kind, payload_json, status, attempts, not_before, next_retry_at, depends_on, coalesce_key,
         origin, claimed_by, claimed_at, last_error_code, last_error_message, created_at, updated_at
  FROM pending_operations;
DROP TABLE pending_operations;
ALTER TABLE pending_operations_v6 RENAME TO pending_operations;
CREATE INDEX pending_ops_ready  ON pending_operations (account_id, status, not_before, next_retry_at);
CREATE INDEX pending_ops_status ON pending_operations (status, updated_at);
-- The rebuild drops v3's index with the old table; dependents lookups, garbage collection and ON DELETE SET NULL need it.
CREATE INDEX pending_ops_depends_on ON pending_operations (depends_on);
"""#

    static func migrate(_ db: Database) throws {
        guard try needsRebuild(db) else { return }
        try db.execute(sql: sql)
    }

    static func needsRebuild(_ db: Database) throws -> Bool {
        guard let table = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'pending_operations'") else {
            return false
        }
        return !(table.contains("'rename_label'") && table.contains("'delete_label'"))
    }

    // After every migrate: the rebuild above is skipped by a store that recorded another build's "v6" without
    // running it. Foreign keys must be off for the rebuild (dropping the table would cascade into pending_op_messages),
    // and that pragma cannot change inside a transaction, so the caller passes a connection outside one.
    /// Returns whether the table was rebuilt.
    @discardableResult
    static func repair(_ db: Database) throws -> Bool {
        guard try needsRebuild(db) else { return false }
        try db.execute(sql: "PRAGMA foreign_keys = OFF")
        let outcome = Result {
            try db.inTransaction {
                // Why: with foreign keys off nothing else notices a reference the rebuild broke; rows that were already
                // orphaned before it are left alone, so an old inconsistency never stops the store from opening
                let before = try queueViolations(db)
                try migrate(db)
                if try queueViolations(db) > before {
                    throw StoreError.integrity("pending_operations rebuild broke a foreign key")
                }
                try SchemaRepair.markRepaired(db)
                return .commit
            }
        }
        // Attempted on every path, so the connection never stays without foreign keys
        do {
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        } catch {
            // Why: the rebuild's error says what went wrong; a pragma failure after it would hide that
            if case .failure(let rebuildError) = outcome {
                Log(.store).error("foreign keys were not turned back on after a failed queue rebuild (\(storeLogCode(error)))")
                throw rebuildError
            }
            throw error
        }
        try outcome.get()
        return true
    }

    private static func queueViolations(_ db: Database) throws -> Int {
        try Row.fetchAll(db, sql: "PRAGMA foreign_key_check(pending_operations)").count
            + Row.fetchAll(db, sql: "PRAGMA foreign_key_check(pending_op_messages)").count
    }
}
