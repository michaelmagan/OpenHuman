import Foundation
import MailModel
import OpenHumanCore
import OpenHumanStore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanMailLive

/// "Select all" for a whole place reads its keys in one pass; they must be the place's pages, key for key.
@Suite(.timeLimit(.minutes(1))) struct ThreadKeysAdapterTests {
    private func pagedKeys(_ adapter: MailStoreAdapter, _ location: MailLocation, _ account: AccountID) async throws -> [ThreadKey] {
        var keys: [ThreadKey] = []
        var after: PageCursor?
        repeat {
            let page = try await adapter.threadPage(location, account: account, after: after, limit: 500)
            keys += page.rows.map(\.id)
            after = page.next
        } while after != nil
        return keys
    }

    @Test func theKeysAreThePlacesPages() async throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        defer { try? store.close() }
        var messages: [MessageUpsert] = []
        for i in 0..<520 {
            messages.append(.fixture("i\(i)", thread: "i\(i)", minutes: i * 2, labels: ["INBOX"]))
            messages.append(.fixture("a\(i)", thread: "a\(i)", minutes: i * 2 + 1, labels: []))
        }
        _ = try store.upsertMessages(messages, account: account, generation: 1)
        let adapter = MailStoreAdapter(store: store)
        for location in [MailLocation.system(.inbox), .system(.done), .system(.allMail)] {
            let paged = try await pagedKeys(adapter, location, account)
            #expect(try await adapter.threadKeys(location, account: account, limit: 10_001) == paged)
        }
        #expect(try await adapter.threadKeys(.system(.inbox), account: account, limit: 2).count == 2)
    }
}
