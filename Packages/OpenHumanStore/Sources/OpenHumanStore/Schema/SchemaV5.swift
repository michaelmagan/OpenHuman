import GRDB

enum SchemaV5 {
    // Two nullable columns, so the compat level stays 1 and older binaries open a v5 file as is. Later migrations,
    // including the iOS sync-id ones still on their branches, are numbered after this one (v6, v7, ...).
    static let sql = #"""
-- A draft whose Gmail copy was found gone while it was still to be sent: one entry per gone copy, with the thread it
-- was in, when it was last known to exist and whether an upload already looked there (JSON, see GoneDraftCheck).
-- Gmail's own clients send a draft under new ids in its thread, so a send of this draft looks there first.
ALTER TABLE drafts ADD COLUMN gone_check_json TEXT;
-- When the draft's Gmail copy was last known to exist (an upload landed, or a drafts sync listed it). It outlives the
-- draft's message row, which sync removes once the Gmail copy is gone.
ALTER TABLE drafts ADD COLUMN gmail_seen_at INTEGER;
"""#

    // Why: a store that recorded another build's "v5" (an iOS branch registered one before renumbering) never runs
    // this one, and every draft upload and every send record would then fail on a missing column. Adding the columns
    // when they are missing is idempotent and keeps the file readable by older binaries
    static func addMissingColumns(_ db: Database) throws {
        guard try db.tableExists("drafts") else { return }
        let present = Set(try db.columns(in: "drafts").map(\.name))
        if !present.contains("gone_check_json") {
            try db.execute(sql: "ALTER TABLE drafts ADD COLUMN gone_check_json TEXT")
        }
        if !present.contains("gmail_seen_at") {
            try db.execute(sql: "ALTER TABLE drafts ADD COLUMN gmail_seen_at INTEGER")
        }
    }
}
