import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct AccountReAddTests {
    private func counts(_ store: MailStore) throws -> (threads: Int, messages: Int) {
        try store.read { db in
            let threads = try Int.fetchOne(db, sql: "SELECT count(*) FROM threads") ?? -1
            let messages = try Int.fetchOne(db, sql: "SELECT count(*) FROM messages") ?? -1
            return (threads, messages)
        }
    }

    @Test func signingInAgainAfterAnInterruptedRemovalStartsFromAFreshAccount() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let messages: [MessageUpsert] = (1...6).map {
            .fixture("m\($0)", thread: "t\($0)", minutes: $0, labels: ["INBOX"])
        }
        _ = try store.upsertMessages(messages, account: account, generation: 1)
        // A removal cut short after its first chunk: the row says removing, some threads are gone, and the sync state
        // still claims a complete mailbox at an old history id
        try store.write { db in
            try db.execute(sql: "UPDATE accounts SET status = 'removing' WHERE account_id = ?", arguments: [account.rawValue])
            try db.execute(sql: """
                DELETE FROM threads WHERE tid IN (SELECT tid FROM threads WHERE account_id = ? LIMIT 3)
                """, arguments: [account.rawValue])
            try db.execute(sql: """
                UPDATE sync_state SET phase = 'incremental', history_id = 900, backfill_complete = 1 WHERE account_id = ?
                """, arguments: [account.rawValue])
        }
        let email = try #require(try store.accounts().first { $0.id == account }?.email)

        let again = try store.addAccount(email: email, displayName: nil, scopes: ["gmail.modify"])

        let left = try counts(store)
        #expect(left.threads == 0 && left.messages == 0, "the half-removed mail is gone")
        let accounts = try store.accounts()
        #expect(accounts.count == 1)
        #expect(accounts.first?.status == .active)
        let state = try store.read { db in
            try Row.fetchOne(db, sql: "SELECT phase, history_id, backfill_complete FROM sync_state WHERE account_id = ?",
                             arguments: [again.rawValue])
        }
        let row = try #require(state)
        #expect(row["phase"] as String == "new")
        #expect((row["history_id"] as Int64?) == nil)
        #expect(row["backfill_complete"] as Bool == false)
    }

    @Test func signingInAgainWhileTheRemovalStillRunsIsRefusedAndKeepsTheNextAccount() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let messages: [MessageUpsert] = (1...4).map {
            .fixture("m\($0)", thread: "t\($0)", minutes: $0, labels: ["INBOX"])
        }
        _ = try store.upsertMessages(messages, account: account, generation: 1)
        let email = try #require(try store.accounts().first { $0.id == account }?.email)

        // The progress callback runs between chunks while the removal is still under way, so the overlapping sign-in
        // happens at a fixed point without threads or waiting
        var overlappingAdd: Result<AccountID, any Error>?
        var overlappingRemoval: (any Error)?
        var statusDuringRemoval: String?
        try store.removeAccountData(account, chunk: 1) { _ in
            guard overlappingAdd == nil else { return }
            overlappingAdd = Result { try store.addAccount(email: email, displayName: nil, scopes: ["gmail.modify"]) }
            do { try store.removeAccountData(account) { _ in } } catch { overlappingRemoval = error }
            statusDuringRemoval = try? store.read { db in
                try String.fetchOne(db, sql: "SELECT status FROM accounts WHERE account_id = ?",
                                    arguments: [account.rawValue])
            }
        }

        let addResult = try #require(overlappingAdd)
        #expect(throws: StoreError.accountRemovalInProgress(account)) { _ = try addResult.get() }
        #expect((overlappingRemoval as? StoreError) == .accountRemovalInProgress(account))
        #expect(statusDuringRemoval == "removing", "the refused sign-in did not revive the row")
        #expect(!store.isRemovalRunning(account))
        #expect(try store.accounts().isEmpty)

        let again = try store.addAccount(email: email, displayName: nil, scopes: ["gmail.modify"])
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: again, removeMissing: false)
        _ = try store.upsertMessages([.fixture("n1", thread: "u1", minutes: 1, labels: ["INBOX"])], account: again,
                                     generation: 1)
        let accounts = try store.accounts()
        #expect(accounts.map(\.id) == [again])
        #expect(accounts.first?.status == .active)
        let left = try counts(store)
        #expect(left.threads == 1 && left.messages == 1, "the new account's mail is kept")
    }

    @Test func signingInAgainToALiveAccountKeepsItsMail() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX"])], account: account,
                                     generation: 1)
        let email = try #require(try store.accounts().first { $0.id == account }?.email)
        let again = try store.addAccount(email: email, displayName: nil, scopes: ["gmail.modify"])
        #expect(again == account)
        let left = try counts(store)
        #expect(left.threads == 1)
    }

    @Test func aChangedGrantLeavesADisabledAccountDisabled() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        try store.setAccountStatus(account, .disabled)
        try store.updateGrantedScopes(account, scopes: ["gmail.modify"])
        let stored = try #require(try store.accounts().first { $0.id == account })
        #expect(stored.status == .disabled)
        #expect(stored.grantedScopes == ["gmail.modify"])

        try store.setAccountStatus(account, .needsReauth)
        try store.updateGrantedScopes(account, scopes: ["gmail.modify"])
        let revived = try #require(try store.accounts().first { $0.id == account })
        #expect(revived.status == .active, "a working grant still clears a sign-in prompt")
    }
}
