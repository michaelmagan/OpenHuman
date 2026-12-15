import Foundation
import MailModel
import OpenHumanCore
import OpenHumanStore
import Synchronization
import Testing
@testable import OpenHumanMailLive

@Suite(.timeLimit(.minutes(1))) struct ConnectivityMergeTests {
    @Test func seedsEachAccountOnceAndUsesObservedSyncStatuses() async throws {
        let store = try MailStore.openInMemoryForTesting()
        let work = try store.addAccount(email: "work@example.com", displayName: nil, scopes: [])
        let initialSync = Date(timeIntervalSince1970: 1_791_000_000)
        try store.updateSyncState(account: work) {
            $0.phase = .incremental
            $0.lastSuccessAt = initialSync
        }

        let reads = Mutex<[AccountID: Int]>([:])
        let (stream, continuation) = AsyncStream.makeStream(of: [AccountID: ConnectivityState].self)
        let merge = ConnectivityMerge(
            readStatus: { id in
                reads.withLock { $0[id, default: 0] += 1 }
                return try? store.syncStatus(account: id)
            },
            observeStatus: { store.observeSyncStatus(account: $0).values() },
            publish: { continuation.yield($0) })
        defer {
            merge.stop()
            continuation.finish()
        }

        var states = stream.makeAsyncIterator()
        merge.accountsChanged(try store.accounts())
        #expect(await states.next() == [work: .online(syncing: false, lastSyncAt: initialSync)])

        let personal = try store.addAccount(email: "personal@example.com", displayName: nil, scopes: [])
        merge.accountsChanged(try store.accounts())
        #expect(await states.next() == [
            work: .online(syncing: false, lastSyncAt: initialSync),
            personal: .online(syncing: true, lastSyncAt: nil),
        ])

        for second in 1...10 {
            for account in [work, personal] {
                let lastSync = initialSync.addingTimeInterval(Double(second))
                try store.updateSyncState(account: account) {
                    $0.phase = .incremental
                    $0.lastSuccessAt = lastSync
                }
                #expect(await states.next()?[account] == .online(syncing: false, lastSyncAt: lastSync))
            }
        }
        #expect(reads.withLock { $0 } == [work: 1, personal: 1])
    }

    @Test func accountStatusChangesPublishReauthentication() async throws {
        let store = try MailStore.openInMemoryForTesting()
        let account = try store.addAccount(email: "work@example.com", displayName: nil, scopes: [])
        var states = connectivity(in: store).makeAsyncIterator()
        #expect(await states.next() == [account: .online(syncing: true, lastSyncAt: nil)])

        try store.setAccountStatus(account, .needsReauth)
        #expect(await states.next() == [account: .needsReauth])
    }

    @Test func observedFailuresPublishOfflineAndRateLimited() async throws {
        let store = try MailStore.openInMemoryForTesting()
        let account = try store.addAccount(email: "work@example.com", displayName: nil, scopes: [])
        let lastSync = Date(timeIntervalSince1970: 1_791_000_000)
        try store.updateSyncState(account: account) {
            $0.phase = .incremental
            $0.lastSuccessAt = lastSync
        }
        var states = connectivity(in: store).makeAsyncIterator()
        #expect(await states.next() == [account: .online(syncing: false, lastSyncAt: lastSync)])

        try store.updateSyncState(account: account) {
            $0.incrementFailures = true
            $0.lastErrorCode = "transport:timed_out"
            $0.lastErrorMessage = "transport:timed_out"
        }
        #expect(await states.next() == [account: .offline(since: lastSync)])

        try store.updateSyncState(account: account) {
            $0.incrementFailures = true
            $0.lastErrorCode = "rate_limited"
            $0.lastErrorMessage = "rate_limited"
        }
        #expect(await states.next() == [account: .rateLimited(until: nil)])
    }

    @Test func removedAccountDisappearsFromTheNextPublish() async throws {
        let store = try MailStore.openInMemoryForTesting()
        let account = try store.addAccount(email: "work@example.com", displayName: nil, scopes: [])
        var states = connectivity(in: store).makeAsyncIterator()
        #expect(await states.next() == [account: .online(syncing: true, lastSyncAt: nil)])

        try store.removeAccountData(account) { _ in }
        #expect(await states.next() == [:])
    }

    private func connectivity(in store: MailStore) -> AsyncStream<[AccountID: ConnectivityState]> {
        SyncSession.connectivity(AsyncStream { $0.finish() }, store: store)
    }
}
