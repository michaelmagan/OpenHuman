import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Synchronization
import Testing
@testable import OpenHumanStore

private func traceStatements(_ store: MailStore, _ body: () throws -> Void) throws -> [String] {
    let seen = Mutex<[String]>([])
    try store.writeOutsideTransaction { db in
        db.trace(options: .statement) { event in
            if case let .statement(statement) = event, !statement.sql.hasPrefix("--") {
                seen.withLock { $0.append(statement.sql) }
            }
        }
    }
    defer { _ = try? store.writeOutsideTransaction { db in db.trace(options: [], nil) } }
    try body()
    return seen.withLock { $0 }
        .filter { !$0.hasPrefix("BEGIN") && !$0.hasPrefix("COMMIT") && !$0.hasPrefix("ROLLBACK")
            && !$0.hasPrefix("SAVEPOINT") && !$0.hasPrefix("RELEASE") && !$0.hasPrefix("PRAGMA") }
}

private func ftsMatches(_ store: MailStore, _ query: String) throws -> [String] {
    try store.read { db in
        try String.fetchAll(db, sql: """
            SELECT m.gmail_message_id FROM messages_fts JOIN messages m ON m.mid = messages_fts.rowid
            WHERE messages_fts MATCH ? ORDER BY m.gmail_message_id
            """, arguments: [query])
    }
}

@Suite struct WritePathAndFTSPerfTests {
    @Test func metadataAndLabelOnlyUpsertsSkipFTSReindexAndSearchDocReads() throws {
        let f = try AggregationFixture()
        var initial = MessageUpsert.fixture("m1", thread: "t1", labels: ["INBOX", "UNREAD"],
                                            from: "alice@example.com", fromName: "Alice",
                                            subject: "Quarterly roadmap", snippet: "initial preview", history: 10)
        initial.attachments = [
            AttachmentUpsert(partID: "1", filename: "roadmap.pdf", mimeType: "application/pdf", size: 42, isInline: false),
        ]
        try f.upsert([initial])
        #expect(try ftsMatches(f.store, "\"roadmap\"") == ["m1"])
        #expect(try ftsMatches(f.store, "\"preview\"") == ["m1"])

        try f.store.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER guard_search_docs_update AFTER UPDATE ON message_search_docs BEGIN
                    SELECT RAISE(ABORT, 'unexpected message_search_docs update');
                END;
                CREATE TEMP TRIGGER guard_search_docs_delete AFTER DELETE ON message_search_docs BEGIN
                    SELECT RAISE(ABORT, 'unexpected message_search_docs delete');
                END;
                """)
        }
        defer {
            _ = try? f.store.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS guard_search_docs_update; DROP TRIGGER IF EXISTS guard_search_docs_delete;")
            }
        }

        // 1. Label-only & historyID-only metadata upsert skips FTS and message_search_docs completely.
        var labelOnly = initial
        labelOnly.historyID = HistoryID(11)
        labelOnly.labelIDs = [GmailLabelID("INBOX"), GmailLabelID("STARRED")]
        let labelOnlySQL = try traceStatements(f.store) {
            try f.upsert([labelOnly])
        }
        #expect(labelOnlySQL.filter { $0.contains("message_search_docs") }.isEmpty)
        let msg = try #require(try f.store.message(account: f.account, gmailMessageID: GmailMessageID("m1")))
        #expect(msg.isStarred && !msg.isUnread)

        // 2. Non-searchable header change (list_id, in_reply_to, bcc) also skips FTS and message_search_docs.
        var nonSearchHeader = labelOnly
        nonSearchHeader.historyID = HistoryID(12)
        nonSearchHeader.headers?.listID = "<eng.example.com>"
        nonSearchHeader.headers?.inReplyTo = "<parent@example.com>"
        nonSearchHeader.headers?.bcc = [EmailAddress(email: "hidden@example.com")]
        let nonSearchSQL = try traceStatements(f.store) {
            try f.upsert([nonSearchHeader])
        }
        #expect(nonSearchSQL.filter { $0.contains("message_search_docs") }.isEmpty)

        // 3. Generation-only resync upsert skips both message_search_docs AND ThreadAggregator writes.
        let resyncSQL = try traceStatements(f.store) {
            _ = try f.store.upsertMessages([nonSearchHeader], account: f.account, generation: 2)
        }
        #expect(resyncSQL.filter { $0.contains("message_search_docs") }.isEmpty)
        #expect(resyncSQL.filter { $0.contains("UPDATE threads") || $0.contains("thread_labels") }.isEmpty)

        // 4. After body is stored, a snippet-only metadata upsert skips message_search_docs and keeps body indexed.
        try f.store.write { db in
            try db.execute(sql: "DROP TRIGGER guard_search_docs_update")
        }
        try f.store.storeBodies([
            (GmailMessageID("m1"), .fixture(text: "Detailed zeppelin engineering notes"),
             [AttachmentUpsert(partID: "1", filename: "roadmap.pdf", mimeType: "application/pdf", size: 42, isInline: false)]),
        ], account: f.account)
        #expect(try ftsMatches(f.store, "\"zeppelin\"") == ["m1"])

        try f.store.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER guard_search_docs_update AFTER UPDATE ON message_search_docs BEGIN
                    SELECT RAISE(ABORT, 'unexpected message_search_docs update');
                END
                """)
        }
        var snippetAfterBody = nonSearchHeader
        snippetAfterBody.historyID = HistoryID(13)
        snippetAfterBody.snippet = "completely different server snippet"
        let snippetSQL = try traceStatements(f.store) {
            _ = try f.store.upsertMessages([snippetAfterBody], account: f.account, generation: 2)
        }
        #expect(snippetSQL.filter { $0.contains("message_search_docs") }.isEmpty)
        #expect(try ftsMatches(f.store, "\"zeppelin\"") == ["m1"])

        // 5. Real searchable field change updates FTS5 accurately.
        try f.store.write { db in
            try db.execute(sql: "DROP TRIGGER guard_search_docs_update; DROP TRIGGER guard_search_docs_delete;")
        }
        var subjectChanged = snippetAfterBody
        subjectChanged.historyID = HistoryID(14)
        subjectChanged.headers?.subject = "Revised telemetry charter"
        subjectChanged.headers?.from = EmailAddress(name: "Nadia Vance", email: "nadia@example.com")
        _ = try f.store.upsertMessages([subjectChanged], account: f.account, generation: 2)
        #expect(try ftsMatches(f.store, "\"telemetry\"") == ["m1"])
        #expect(try ftsMatches(f.store, "participants : \"nadia\"") == ["m1"])
        #expect(try ftsMatches(f.store, "subject : \"roadmap\"").isEmpty)
        #expect(try ftsMatches(f.store, "\"quarterly\"").isEmpty)
        #expect(try ftsMatches(f.store, "attachment_names : \"roadmap\"") == ["m1"])
    }

    @Test func batchUpsertStatementBudgetAndAggregationParity() throws {
        let f = try AggregationFixture()
        let batch = (0..<40).map { i in
            MessageUpsert.fixture(
                "bm-\(i)", thread: "bt-\(i / 2)", minutes: i,
                labels: i % 2 == 0 ? ["INBOX", "UNREAD"] : ["INBOX", "STARRED"],
                from: "sender\(i % 10)@example.com", fromName: "Sender \(i % 10)",
                subject: "Topic \(i / 2) keyword\(i)", snippet: "Snippet for message \(i)", history: UInt64(100 + i))
        }
        let statements = try traceStatements(f.store) {
            let result = try f.upsert(batch)
            #expect(result.inserted == 40)
            #expect(result.touchedThreads.count == 20)
        }

        // Batched ThreadAggregator reads each table once for all 20 threads instead of 20 times.
        #expect(statements.filter { $0.contains("FROM threads WHERE tid") }.count <= 1)
        #expect(statements.filter { $0.contains("FROM drafts WHERE tid") }.count <= 1)
        #expect(statements.filter { $0.contains("FROM snoozes WHERE tid") }.count <= 1)
        #expect(statements.filter { $0.contains("FROM reminders WHERE tid") }.count <= 1)
        #expect(statements.filter { $0.contains("FROM thread_labels WHERE tid") }.count <= 1)
        // With no pending operations, effective labels are written directly in INSERT (zero LabelOverlay UPDATEs).
        #expect(statements.filter { $0.contains("UPDATE messages SET label_ids") }.isEmpty)
        // Brand new messages skip SELECT on message_search_docs before INSERT.
        #expect(statements.filter { $0.contains("FROM message_search_docs") }.isEmpty)

        #expect(try f.store.label(account: f.account, key: "INBOX")?.totalThreads == 20)
        #expect(try f.store.label(account: f.account, key: "INBOX")?.unreadThreads == 20)
        #expect(try f.store.label(account: f.account, key: "STARRED")?.totalThreads == 20)
        let row = try f.threadRow("bt-5")
        #expect((row["message_count"] as Int) == 2)
        #expect((row["unread_count"] as Int) == 1)
        #expect((row["is_starred"] as Bool) == true)
        #expect(try ftsMatches(f.store, "\"keyword17\"") == ["bm-17"])

        // Duplicate gmailMessageID in the same batch applies sequentially without stale prefetch.
        let dupResult = try f.upsert([
            .fixture("dup-1", thread: "dup-t", minutes: 50, labels: ["INBOX", "UNREAD"], subject: "First", history: 200),
            .fixture("dup-1", thread: "dup-t", minutes: 50, labels: ["INBOX", "STARRED"], subject: "Second", history: 201),
        ])
        #expect(dupResult.inserted == 1 && dupResult.updated == 1)
        let dupMsg = try #require(try f.store.message(account: f.account, gmailMessageID: GmailMessageID("dup-1")))
        #expect(dupMsg.subject == "Second" && dupMsg.isStarred && !dupMsg.isUnread)
        #expect(try ftsMatches(f.store, "\"Second\"") == ["dup-1"])
        #expect(try ftsMatches(f.store, "\"First\"").isEmpty)
    }

    @Test func batchStoreBodiesAndLabelDeltasStatementBudgetAndOverlayParity() throws {
        let f = try AggregationFixture()
        try f.upsert((0..<20).map { i in
            .fixture("m\(i)", thread: "t\(i / 2)", minutes: i, labels: ["INBOX", "UNREAD"],
                     subject: "Body test \(i)", snippet: "preview \(i)", history: 10)
        })

        let bodies: [(GmailMessageID, MessageBodyUpsert, [AttachmentUpsert])] = (0..<20).map { i in
            (GmailMessageID("m\(i)"),
             MessageBodyUpsert.fixture(text: "Full unique token\(i) body content"),
             [AttachmentUpsert(partID: "1", filename: "doc-\(i).pdf", mimeType: "application/pdf", size: 100 + i, isInline: false)])
        }
        let bodySQL = try traceStatements(f.store) {
            try f.store.storeBodies(bodies, account: f.account)
        }
        #expect(bodySQL.filter { $0.contains("FROM message_search_docs") }.count == 1)
        #expect(bodySQL.filter { $0.contains("FROM attachments WHERE mid") }.count == 1)
        #expect(bodySQL.filter { $0.contains("FROM threads WHERE tid") }.count == 1)
        #expect(try ftsMatches(f.store, "\"token14\"") == ["m14"])
        #expect(try ftsMatches(f.store, "attachment_names : \"doc-14\"") == ["m14"])

        // Re-storing identical bodies + attachments skips message_search_docs and attachment row rewrites.
        let repeatBodySQL = try traceStatements(f.store) {
            try f.store.storeBodies(bodies, account: f.account)
        }
        #expect(repeatBodySQL.filter { $0.contains("INSERT INTO message_search_docs") }.isEmpty)
        #expect(repeatBodySQL.filter { $0.contains("INSERT INTO attachments") }.isEmpty)

        // Batch label deltas with no pending ops write effective labels in one pass and batch ThreadAggregator reads.
        var deltas: [LabelDelta] = (0..<20).map { i in
            LabelDelta(gmailMessageID: GmailMessageID("m\(i)"), historyID: HistoryID(20),
                       added: [GmailLabelID("STARRED")], removed: [GmailLabelID("UNREAD")])
        }
        deltas.append(LabelDelta(gmailMessageID: GmailMessageID("m0"), historyID: HistoryID(21),
                                 added: [], removed: [GmailLabelID("INBOX")]))
        deltas.append(LabelDelta(gmailMessageID: GmailMessageID("m1"), historyID: HistoryID(5),
                                 added: [], removed: [GmailLabelID("INBOX")]))
        let deltaSQL = try traceStatements(f.store) {
            let result = try f.store.applyLabelDeltas(deltas, account: f.account)
            #expect(result.updated == 21 && result.skippedStale == 1)
        }
        #expect(deltaSQL.filter { $0.contains("UPDATE messages SET label_ids") }.isEmpty)
        #expect(deltaSQL.filter { $0.contains("FROM threads WHERE tid") }.count == 1)
        #expect(try f.store.label(account: f.account, key: "INBOX")?.unreadThreads == 0)
        #expect(try f.store.label(account: f.account, key: "STARRED")?.totalThreads == 10)
        let m0 = try #require(try f.store.message(account: f.account, gmailMessageID: GmailMessageID("m0")))
        #expect(!m0.labelIDs.contains(GmailLabelID("INBOX")) && m0.isStarred && !m0.isUnread)

        // With an active pending operation, batched LabelOverlay still preserves the optimistic overlay.
        let t5 = try f.ref("t5")
        _ = try f.store.apply(.archive([t5]), origin: .app)
        #expect(try f.store.label(account: f.account, key: "INBOX")?.totalThreads == 9)
        _ = try f.store.applyLabelDeltas([
            LabelDelta(gmailMessageID: GmailMessageID("m10"), historyID: HistoryID(25),
                       added: [GmailLabelID("IMPORTANT")], removed: []),
            LabelDelta(gmailMessageID: GmailMessageID("m11"), historyID: HistoryID(25),
                       added: [GmailLabelID("IMPORTANT")], removed: []),
        ], account: f.account)
        // Archived overlay on t5 must stay in effect until the pending archive completes.
        #expect(try f.store.label(account: f.account, key: "INBOX")?.totalThreads == 9)
        #expect((try f.threadRow("t5")["is_important"] as Bool) == true)
    }

    @Test func searchTextNormalizerASCIIFastPathMatchesEdgeCases() {
        #expect(SearchTextNormalizer.normalizeField("") == "")
        #expect(SearchTextNormalizer.normalizeField("already clean text") == "already clean text")
        #expect(SearchTextNormalizer.normalizeField("  leading\tand\r\nmultiple   spaces\u{000B}\u{000C}  ") == "leading and multiple spaces")
        #expect(SearchTextNormalizer.normalizeBody("a > b\nc > d") == "a > b c > d")
        let shortWithQuote = "Short reply\n  > quoted line"
        #expect(SearchTextNormalizer.normalizeBody(shortWithQuote) == "Short reply > quoted line")
        let longBody = String(repeating: "alpha ", count: 40) + "\n  > dropped quote"
        let normalizedLong = SearchTextNormalizer.normalizeBody(longBody)
        #expect(!normalizedLong.contains("dropped") && normalizedLong.count >= SearchTextNormalizer.quoteDropMinimum)

        let overCap = String(repeating: "x", count: SearchTextNormalizer.maxBodyBytes - 1) + "   y"
        let capped = SearchTextNormalizer.normalizeField(overCap)
        #expect(capped.utf8.count == SearchTextNormalizer.maxBodyBytes)
        #expect(capped.hasSuffix(" "))

        let trailingAtCap = String(repeating: "x", count: SearchTextNormalizer.maxBodyBytes - 1) + "   "
        #expect(SearchTextNormalizer.normalizeField(trailingAtCap).utf8.count == SearchTextNormalizer.maxBodyBytes - 1)
    }

    @Test func batchDeleteMessagesCleansFTSAndReaggregates() throws {
        let f = try AggregationFixture()
        try f.upsert((0..<12).map { i in
            .fixture("d\(i)", thread: "dt\(i / 2)", minutes: i, labels: ["INBOX", "UNREAD"],
                     subject: "Delete target deltok\(i)z", history: 10)
        })
        let toDelete = [0, 1, 2, 4, 6, 8, 10].map { GmailMessageID("d\($0)") }
        let res = try f.store.deleteMessages(toDelete, account: f.account, historyID: HistoryID(50))
        #expect(res.updated == 7)
        #expect(try f.store.label(account: f.account, key: "INBOX")?.totalThreads == 5)
        // The trigram tokenizer matches substrings, so each token ends in "z" to keep "deltok1" from matching "deltok11".
        #expect(try ftsMatches(f.store, "\"deltok0z\"").isEmpty)
        #expect(try ftsMatches(f.store, "\"deltok1z\"").isEmpty)
        #expect(try ftsMatches(f.store, "\"deltok3z\"") == ["d3"])
        #expect(try ftsMatches(f.store, "\"deltok\"") == ["d11", "d3", "d5", "d7", "d9"])
        try f.store.write { db in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM message_search_docs") == 5)
            // Fails with SQLITE_CORRUPT if the index holds entries for rows no longer in message_search_docs.
            try db.execute(sql: "INSERT INTO messages_fts (messages_fts, rank) VALUES ('integrity-check', 1)")
        }
        let stale = try f.upsert([.fixture("d0", thread: "dt0", history: 40)])
        #expect(stale.skippedTombstoned == 1 && stale.inserted == 0)
    }
}
