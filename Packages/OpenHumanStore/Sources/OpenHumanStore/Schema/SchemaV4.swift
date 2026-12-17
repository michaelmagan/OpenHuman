enum SchemaV4 {
    // One nullable column, so the compat level stays 1 and older binaries open a v4 file as is.
    static let sql = #"""
-- MailStore.contentDigest of a draft's content at its last synced moment. DraftMutations.bump records it when a
-- local change first makes a clean row dirty; it is read only while the row is dirty, to tell an edit of the text
-- from a change of only the schedule or review state when the Gmail copy is gone. 'gone' instead marks a draft
-- already reported as gone that the user changed again, so its next upload creates it again.
ALTER TABLE drafts ADD COLUMN synced_digest TEXT;
"""#
}
