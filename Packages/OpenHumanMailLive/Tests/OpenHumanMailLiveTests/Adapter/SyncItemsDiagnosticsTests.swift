import Foundation
import MailModel
import OpenHumanCore
import OpenHumanStore
import Testing
@testable import OpenHumanMailLive

@Suite struct SyncItemsDiagnosticsTests {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func item(_ id: String, kind: SyncFailedItem.Kind = .message, skipped: Bool, code: String = "server_500",
                      minutes: Double, retired: Bool = false) -> SyncFailedItem {
        let at = start.addingTimeInterval(minutes * 60)
        return SyncFailedItem(kind: kind, gmailID: id, attempts: 3, errorCode: code, firstFailedAt: start,
                              lastFailedAt: at, skipped: skipped, skippedAt: skipped ? at : nil,
                              retiredAt: retired ? at : nil)
    }

    @Test func heldSkippedAndRetiredItemsAreListedHeldFirst() throws {
        let store = try MailStore.openInMemoryForTesting()
        let account = try store.addAccount(email: "me@example.com", displayName: "Me", scopes: ["gmail.readonly"])
        try store.setSyncFailedItems([item("18f0a", skipped: true, minutes: 5),
                                      item("18f0b", kind: .thread, skipped: false, minutes: 1),
                                      item("18f0c", skipped: false, minutes: 9)],
                                     retired: [item("18f0d", skipped: true, code: "mapping", minutes: 2, retired: true)],
                                     account: account)

        let snapshot = try MailStoreAdapter.diagnostics(store, connectivity: [:], now: start)

        let items = try #require(snapshot.accounts.first?.syncItems)
        #expect(items.map(\.gmailID) == ["18f0c", "18f0b", "18f0a", "18f0d"])
        #expect(items.map(\.state) == ["held", "held", "skipped", "retired"])
        #expect(items[1].kind == "thread" && items[3].errorCode == "mapping")
        #expect(items[3].retiredAt == start.addingTimeInterval(120) && items[0].retiredAt == nil)
    }

    @Test func anAccountWithoutFailingItemsListsNone() throws {
        let store = try MailStore.openInMemoryForTesting()
        _ = try store.addAccount(email: "me@example.com", displayName: "Me", scopes: ["gmail.readonly"])
        let snapshot = try MailStoreAdapter.diagnostics(store, connectivity: [:], now: start)
        #expect(snapshot.accounts.count == 1 && snapshot.accounts.first?.syncItems == nil)
    }
}
