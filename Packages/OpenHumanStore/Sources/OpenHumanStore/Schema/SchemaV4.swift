enum SchemaV4 {
    // The queue's kind list is a CHECK, which SQLite cannot widen in place: the table is rebuilt with the same columns
    // and rows, and rename_label and delete_label added. Foreign keys are off while a migration runs, so the tables
    // that reference pending_operations (pending_op_messages, depends_on) keep their rows.
    static let sql = #"""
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
}
