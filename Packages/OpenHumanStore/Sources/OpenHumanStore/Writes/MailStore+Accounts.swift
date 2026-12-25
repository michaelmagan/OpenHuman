import Foundation
import GRDB
import OpenHumanCore
import Synchronization

extension MailStore: AccountStoring {
    public func addAccount(email: String, displayName: String?, scopes: [String]) throws -> AccountID {
        let found = try read { db in
            try Row.fetchOne(db, sql: "SELECT account_id, status FROM accounts WHERE email = ?", arguments: [email])
        }
        if let found {
            let id = AccountID(found["account_id"] as Int64)
            // Why: the running removal would go on to delete whatever account holds this id when it finishes,
            // including a fresh account given the same id once the old row is gone
            if isRemovalRunning(id) { throw StoreError.accountRemovalInProgress(id) }
            // Why: a removal cut short (quit, crash, full disk) leaves the row 'removing' with half its threads gone
            // and sync state that says the mailbox is complete. Reviving that row would resume incremental sync over
            // the gap, so the removal is finished first and the account starts again from a fresh row.
            if (found["status"] as String) == "removing" {
                try removeAccountData(id) { _ in }
            }
        }
        return try write { db in
            let now = nowMillis()
            if let existing = try Int64.fetchOne(db, sql: "SELECT account_id FROM accounts WHERE email = ?",
                                                 arguments: [email]) {
                if isRemovalRunning(AccountID(existing)) {
                    throw StoreError.accountRemovalInProgress(AccountID(existing))
                }
                try db.execute(sql: """
                    UPDATE accounts SET granted_scopes = ?, status = 'active', updated_at = ?,
                           display_name = COALESCE(?, display_name) WHERE account_id = ?
                    """, arguments: [scopes.joined(separator: " "), now, displayName, existing])
                return AccountID(existing)
            }
            let position = (try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM accounts")) ?? 0
            try db.execute(sql: """
                INSERT INTO accounts (email, display_name, position, granted_scopes, added_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [email, displayName, position, scopes.joined(separator: " "), now, now])
            let id = db.lastInsertedRowID
            let virtuals: [(String, String, Int, Int)] = [
                ("oh:allmail", "All Mail", 0, -1), ("oh:snoozed", "Snoozed", 1, 1),
                ("oh:scheduled", "Scheduled", 2, 1), ("oh:reminders", "Reminders", 3, 1),
                ("oh:waiting", "Waiting", 4, 1),
            ]
            for (key, name, pos, dir) in virtuals {
                try db.execute(sql: """
                    INSERT INTO labels (account_id, key, kind, name, display_name, position, sort_direction, updated_at)
                    VALUES (?, ?, 'virtual', ?, ?, ?, ?, ?)
                    """, arguments: [id, key, name, name, pos, dir, now])
            }
            try db.execute(sql: """
                INSERT INTO labels (account_id, key, kind, name, display_name, position, updated_at)
                VALUES (?, 'oh:split:other', 'split', 'Other', 'Other', 1000000, ?)
                """, arguments: [id, now])
            try db.execute(sql: "INSERT INTO sync_state (account_id, updated_at) VALUES (?, ?)", arguments: [id, now])
            try Self.seedDefaultSplits(db, account: id, email: email, now: now)
            return AccountID(id)
        }
    }

    // Records a changed grant. Unlike addAccount it leaves a disabled or removing account as it is.
    public func updateGrantedScopes(_ id: AccountID, scopes: [String]) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE accounts SET granted_scopes = ?, updated_at = ?,
                       status = CASE WHEN status IN ('disabled', 'removing') THEN status ELSE 'active' END
                WHERE account_id = ?
                """, arguments: [scopes.joined(separator: " "), nowMillis(), id.rawValue])
            if db.changesCount == 0 { throw StoreError.notFound("account \(id.rawValue)") }
        }
    }

    public func setAccountStatus(_ id: AccountID, _ status: AccountStatus) throws {
        try write { db in
            try db.execute(sql: "UPDATE accounts SET status = ?, updated_at = ? WHERE account_id = ?",
                           arguments: [status.rawValue, nowMillis(), id.rawValue])
            if db.changesCount == 0 { throw StoreError.notFound("account \(id.rawValue)") }
        }
    }

    public func updateAccount(_ id: AccountID, alias: String?, color: String?, position: Int?,
                              displayName: String?) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE accounts SET alias = COALESCE(?, alias), color = COALESCE(?, color),
                       position = COALESCE(?, position), display_name = COALESCE(?, display_name), updated_at = ?
                WHERE account_id = ?
                """, arguments: [alias, color, position, displayName, nowMillis(), id.rawValue])
            if db.changesCount == 0 { throw StoreError.notFound("account \(id.rawValue)") }
        }
    }

    public func setAccountAlias(_ id: AccountID, _ alias: String?) throws {
        try write { db in
            try db.execute(sql: "UPDATE accounts SET alias = ?, updated_at = ? WHERE account_id = ?",
                           arguments: [alias, nowMillis(), id.rawValue])
            if db.changesCount == 0 { throw StoreError.notFound("account \(id.rawValue)") }
        }
    }

    public func removeAccountData(_ id: AccountID, progress: (Double) -> Void) throws {
        try removeAccountData(id, chunk: Self.removalChunk, progress: progress)
    }

    func removeAccountData(_ id: AccountID, chunk: Int, progress: (Double) -> Void) throws {
        let key = removalKey(id)
        let claimed = Self.removalsRunning.withLock { $0.insert(key).inserted }
        guard claimed else { throw StoreError.accountRemovalInProgress(id) }
        defer { _ = Self.removalsRunning.withLock { $0.remove(key) } }
        let total = try read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM threads WHERE account_id = ?", arguments: [id.rawValue]) ?? 0
        }
        let draftFolders = try write { db -> [String] in
            try db.execute(sql: "UPDATE accounts SET status = 'removing', updated_at = ? WHERE account_id = ?",
                           arguments: [nowMillis(), id.rawValue])
            if db.changesCount == 0 { throw StoreError.notFound("account \(id.rawValue)") }
            return try String.fetchAll(db, sql: "SELECT draft_uuid FROM drafts WHERE account_id = ?", arguments: [id.rawValue])
        }
        var deleted = 0
        while true {
            let n = try write { db -> Int in
                try db.execute(sql: """
                    DELETE FROM threads WHERE tid IN (SELECT tid FROM threads WHERE account_id = ? LIMIT ?)
                    """, arguments: [id.rawValue, chunk])
                return db.changesCount
            }
            if n == 0 { break }
            deleted += n
            progress(total == 0 ? 0 : min(0.99, Double(deleted) / Double(total)))
        }
        if bumpsChangeFeed {
            try Self.removeIfPresent(location.attachmentsDirectory.appendingPathComponent(String(id.rawValue), isDirectory: true))
        }
        for uuid in draftFolders { try deleteDraftDirectory(uuid) }
        // Why: kept text not stored yet would otherwise stay on disk, and be stored at the next launch in whichever
        // account is given this id next
        if bumpsChangeFeed {
            for name in DraftFiles.keptRecordFolders(of: id, in: location.draftsDirectory, fileManager: .default) {
                try? deleteDraftDirectory(name)
            }
        }
        try write { db in
            try db.execute(sql: "DELETE FROM accounts WHERE account_id = ?", arguments: [id.rawValue])
            try db.execute(sql: "DELETE FROM settings WHERE scope = ?", arguments: ["account:\(id.rawValue)"])
        }
        progress(1)
    }

    static let removalChunk = 1000

    // Account removals running in this process, keyed by database file and account id, so that every store opened
    // on the same file sees them
    private static let removalsRunning = Mutex<Set<String>>([])

    private func removalKey(_ id: AccountID) -> String {
        let database = bumpsChangeFeed ? location.databaseURL.path : "memory:" + writerID
        return database + "#" + String(id.rawValue)
    }

    func isRemovalRunning(_ id: AccountID) -> Bool {
        let key = removalKey(id)
        return Self.removalsRunning.withLock { $0.contains(key) }
    }

    private static func seedDefaultSplits(_ db: Database, account: Int64, email: String, now: Int64) throws {
        _ = try seedSplit(db, account: account, email: email, DefaultSplits.seed(.important), role: "important", now: now)
        let calendar = try seedSplit(db, account: account, email: email, DefaultSplits.seed(.calendar), role: nil, now: now)
        let hidden = String(decoding: try JSONEncoder().encode([calendar]), as: UTF8.self)
        try db.execute(sql: "INSERT INTO settings (scope, key, value_json, updated_at) VALUES (?, ?, ?, ?)",
                       arguments: [scopeString(.account(AccountID(account))), SettingKey<[String]>.hideSplitWhenEmpty.name,
                                   hidden, now])
    }

    // Why: the sync id comes from the address and the kind, so every device that adds this account seeds the same split
    private static func seedSplit(_ db: Database, account: Int64, email: String, _ seed: DefaultSplits.Seed, role: String?,
                                  now: Int64) throws -> String {
        let splitID = UUID().uuidString
        try db.execute(sql: """
            INSERT INTO labels (account_id, key, kind, name, display_name, position, updated_at)
            VALUES (?, ?, 'split', ?, ?, ?, ?)
            """, arguments: [account, "oh:split:" + splitID, seed.name, seed.name, seed.position, now])
        let labelRid = db.lastInsertedRowID
        let ruleJSON = String(decoding: try JSONEncoder().encode(seed.rule), as: UTF8.self)
        let syncID = DefaultSplits.syncID(accountEmail: email, kind: seed.kind)
        // A split that still holds this id (an earlier copy of the account) gives it up; its sync id goes back to its own
        try db.execute(sql: "UPDATE splits SET sync_id = split_id WHERE sync_id = ?", arguments: [syncID])
        // The account starts again with this default split
        try db.execute(sql: "DELETE FROM removed_default_splits WHERE sync_id = ?", arguments: [syncID])
        try db.execute(sql: """
            INSERT INTO splits (split_id, account_id, label_rid, name, position, rule_text, rule_json, enabled, role,
                                sync_id, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?)
            """, arguments: [splitID, account, labelRid, seed.name, seed.position, seed.ruleText, ruleJSON, role, syncID,
                             now, now])
        return splitID
    }
}
