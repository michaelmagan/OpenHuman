enum SchemaV3 {
    // Indexes only: no table or row changes, so the compat level stays 1 and older binaries open a v3 file as is.
    // A partial index serves a query only when the query's WHERE repeats every term of the index's WHERE. Keep the
    // statements named below in step with these predicates; SchemaV3Tests checks their query plans.
    // Columns that appear only in a partial index's WHERE are listed as key columns too: SQLite treats such a
    // column as available from the index only in some `col = constant` cases, and the counts must not read rows.
    static let sql = #"""
-- Queue: dependents lookups, the garbage collection NOT EXISTS, and the ON DELETE SET NULL action of depends_on.
CREATE INDEX pending_ops_depends_on ON pending_operations (depends_on);
-- Search "bodies partially indexed" count in MailStore+Searching (incompleteReasons): index-only.
CREATE INDEX messages_need_body_visible ON messages (account_id, body_state, in_trash, in_spam, is_draft) WHERE body_state < 2 AND in_trash = 0 AND in_spam = 0 AND is_draft = 0;
-- Semantic source count (indexableCountSQL): eligible = all - (draft or spam).
CREATE INDEX messages_draft_or_spam ON messages (account_id, is_draft, in_spam) WHERE is_draft = 1 OR in_spam = 1;
-- Stored bodies against the body cap (storedBodyCountSQL).
CREATE INDEX messages_body_stored ON messages (account_id, body_state) WHERE body_state = 2;
"""#
}
