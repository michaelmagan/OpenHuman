import Foundation
import GRDB
import Testing
@testable import OpenHumanStore

@Suite struct SchemaV6MigrationTests {
    @Test func theQueueTableIsRebuiltWithEveryRowAndTheNewKinds() throws {
        let queue = try DatabaseQueue()
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: SchemaV1.sql)
            try db.execute(sql: SchemaV2.sql)
            try db.execute(sql: SchemaV3.sql)
            try db.execute(sql: """
                INSERT INTO accounts (email, added_at, updated_at) VALUES ('me@example.com', 1, 1)
                """)
            let account = db.lastInsertedRowID
            for (kind, payload, depends) in [("create_label", #"{"name":"A"}"#, nil as Int64?),
                                             ("modify_labels", #"{"ids":["m1"]}"#, 1)] {
                try db.execute(sql: """
                    INSERT INTO pending_operations (account_id, kind, payload_json, depends_on, created_at, updated_at)
                    VALUES (?, ?, ?, ?, 1, 1)
                    """, arguments: [account, kind, payload, depends])
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO pending_operations (account_id, kind, payload_json, created_at, updated_at)
                    VALUES (\(account), 'rename_label', '{}', 1, 1)
                    """)
            }
            try db.execute(sql: SchemaV6.sql)
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT op_id, kind, payload_json, depends_on FROM pending_operations ORDER BY op_id")
            #expect(rows.map { $0["kind"] as String } == ["create_label", "modify_labels"])
            #expect(rows[1]["depends_on"] as Int64? == 1)
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            let indexes = try db.indexes(on: "pending_operations").map(\.name)
            #expect(indexes.contains("pending_ops_ready") && indexes.contains("pending_ops_status"))
            #expect(indexes.contains("pending_ops_depends_on"), "the index schema v3 added survives the rebuild")
        }
        try queue.write { db in
            for kind in ["rename_label", "delete_label"] {
                try db.execute(sql: """
                    INSERT INTO pending_operations (account_id, kind, payload_json, created_at, updated_at)
                    VALUES (1, ?, '{"labelID":"Label_1"}', 1, 1)
                    """, arguments: [kind])
            }
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_operations") == 4)
        }
    }

    /// The real migrator on a version-3 database that holds a queued operation, a dependent operation and a message
    /// row that points at the queue: the rebuild must keep every row and every reference.
    @Test func theRealMigratorKeepsQueueRowsDependenciesAndMessageLinks() throws {
        let queue = try DatabaseQueue()
        let migrator = MailStore.migrator()
        try migrator.migrate(queue, upTo: "v3")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO accounts (email, added_at, updated_at) VALUES ('me@example.com', 1, 1)")
            try db.execute(sql: "INSERT INTO threads (account_id, gmail_thread_id, updated_at) VALUES (1, 't1', 1)")
            try db.execute(sql: """
                INSERT INTO messages (account_id, gmail_message_id, tid, internal_date, updated_at) VALUES (1, 'm1', 1, 1, 1)
                """)
            try db.execute(sql: """
                INSERT INTO pending_operations (op_id, account_id, kind, payload_json, created_at, updated_at)
                VALUES (1, 1, 'modify_labels', '{}', 1, 1)
                """)
            try db.execute(sql: """
                INSERT INTO pending_operations (op_id, account_id, kind, payload_json, depends_on, created_at, updated_at)
                VALUES (2, 1, 'trash', '{}', 1, 1, 1)
                """)
            try db.execute(sql: "INSERT INTO pending_op_messages (mid, op_id) VALUES (1, 1)")
        }
        try migrator.migrate(queue)
        try queue.read { db in
            let ops = try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_operations")
            let depends = try Int.fetchOne(db, sql: "SELECT depends_on FROM pending_operations WHERE op_id = 2")
            let links = try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_op_messages")
            let broken = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            #expect(ops == 2)
            #expect(depends == 1)
            #expect(links == 1, "the link row survives the rebuild")
            #expect(broken.isEmpty)
        }
    }
}
