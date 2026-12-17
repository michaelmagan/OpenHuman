import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

private func draftColumns(_ db: Database) throws -> [String] {
    try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('drafts') ORDER BY cid")
}

private func draftRows(_ db: Database) throws -> [String] {
    try Row.fetchAll(db, sql: """
        SELECT draft_uuid, account_id, subject, body_html, state, local_version, synced_version FROM drafts ORDER BY draft_uuid
        """).map { $0.description }
}

@Suite struct SchemaV4Tests {
    @Test func v4AddsOneNullableColumn() {
        let statements = SchemaV4.sql.split(separator: "\n").filter { !$0.hasPrefix("--") && !$0.isEmpty }.map(String.init)
        #expect(statements == ["ALTER TABLE drafts ADD COLUMN synced_digest TEXT;"])
        #expect(MailStore.maxCompatLevel == 1, "a nullable column keeps the compat level")
    }

    @Test func v3StoreUpgradesToV4AndKeepsItsDrafts() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let corpus = try SyntheticCorpus.generate(.small, in: store)
        let account = corpus.accounts[0]
        for subject in ["First", "Second"] {
            _ = try store.createDraft(account: account, mode: .new, replyTo: nil,
                                      content: MutationFixture.content(subject), origin: .user, reviewState: .none,
                                      agentNote: nil, extraHeaders: [:])
        }
        let location = store.location
        func facts(_ db: Database) throws -> [Int] {
            try ["accounts", "threads", "messages", "message_bodies", "labels", "drafts"].map {
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1
            }
        }
        let before = try store.read(facts)
        let draftsBefore = try store.read(draftRows)
        #expect(draftsBefore.count == 2)
        try store.close()

        let file = try DatabaseQueue(path: location.databaseURL.path)
        try file.writeWithoutTransaction { db in
            try db.execute(sql: "ALTER TABLE drafts DROP COLUMN synced_digest")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v4'")
        }
        let v3Columns = try file.read(draftColumns)
        #expect(!v3Columns.contains("synced_digest"), "the file is now a v3 store")
        try file.close()
        #if DEBUG
        #expect(!MailStore.schemaChangeWouldErase(location), "v1 to v3 are unchanged, so the upgrade keeps the data")
        #endif

        let (again, _) = try openTemp(dir: dir)
        #expect(try again.read(draftColumns) == v3Columns + ["synced_digest"])
        #expect(try again.read(facts) == before)
        #expect(try again.read(draftRows) == draftsBefore)
        let digests = try again.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM drafts WHERE synced_digest IS NOT NULL") }
        #expect(digests == 0)
        #expect(try again.doctor().appliedMigrations == ["v1", "v2", "v3", "v4"])
        #expect(try again.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }.isEmpty)
        #expect(try again.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") } == "ok")
        let backups = try FileManager.default.contentsOfDirectory(atPath: location.directory.path).filter { $0.contains(".pre-erase-") }
        #expect(backups.isEmpty)
    }
}
