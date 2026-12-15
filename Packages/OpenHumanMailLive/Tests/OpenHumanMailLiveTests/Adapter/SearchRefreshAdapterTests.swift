import Foundation
import MailModel
import OpenHumanCore
import OpenHumanStore
import Synchronization
import Testing
@testable import OpenHumanMailLive

/// A test clock that reports each sleep, so a test advances time only once the search is waiting to refresh.
private final class SleepReportingClock: OHClock {
    let base = TestClock()
    let sleeps: AsyncStream<Date>
    private let report: AsyncStream<Date>.Continuation

    init() { (sleeps, report) = AsyncStream.makeStream(of: Date.self) }

    var now: Date { base.now }

    func sleep(until deadline: Date) async throws {
        report.yield(deadline)
        try await base.sleep(until: deadline)
    }

    func advance(by duration: Duration) { base.advance(by: duration) }
}

private func wombat(_ n: Int) -> MessageUpsert {
    MessageUpsert(
        gmailMessageID: GmailMessageID("wombat-\(n)"), gmailThreadID: GmailThreadID("t-wombat-\(n)"),
        historyID: HistoryID(UInt64(n + 1)), internalDate: Date(timeIntervalSince1970: 1_790_000_000 + Double(n) * 60),
        labelIDs: [GmailLabelID("INBOX")], snippet: "Synthetic snippet", sizeEstimate: 1_000,
        headers: MessageHeaderFields(
            subject: "Wombat report \(n)", from: EmailAddress(name: "Keeper", email: "keeper@zoo.example"),
            to: [EmailAddress(email: "me@example.com")], cc: [], bcc: [], replyTo: [], date: nil,
            messageID: "<wombat-\(n)@zoo.example>", inReplyTo: nil, references: []),
        body: nil)
}

private func storeWithOneWombat() throws -> (MailStore, AccountID) {
    let store = try MailStore.openInMemoryForTesting()
    let account = try store.addAccount(email: "me@example.com", displayName: "Me", scopes: ["gmail.readonly"])
    try store.upsertLabels([LabelUpsert(gmailLabelID: GmailLabelID("INBOX"), name: "INBOX", type: "system")],
                           account: account, removeMissing: false)
    _ = try store.upsertMessages([wombat(0)], account: account, generation: 1)
    return (store, account)
}

@Suite struct SearchRefreshAdapterTests {
    static let interval: Duration = .milliseconds(250)

    @Test(.timeLimit(.minutes(1))) func anOpenSearchShowsItsFirstHitsAtOnceAndTheLastWriteOfABurst() async throws {
        let (store, account) = try storeWithOneWombat()
        defer { try? store.close() }
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        let adapter = MailStoreAdapter(store: store, searchRefresh: .init(interval: Self.interval, clock: clock))
        var results = adapter.search("wombat", accounts: [account], limit: 50).makeAsyncIterator()
        #expect(try await results.next()?.hits.count == 1, "the first hits arrive before any refresh interval")

        for n in 1...10 { _ = try store.upsertMessages([wombat(n)], account: account, generation: 1) }
        _ = await sleeps.next()
        clock.advance(by: Self.interval)
        #expect(try await results.next()?.hits.count == 11, "one refresh at the end of the interval sees every write")
    }

    @Test(.timeLimit(.minutes(1))) func aSearchWindowRefreshesOnceForABurstOfWrites() async throws {
        let (store, account) = try storeWithOneWombat()
        defer { try? store.close() }
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        let adapter = MailStoreAdapter(store: store, searchRefresh: .init(interval: Self.interval, clock: clock))
        var windows = adapter.threadWindow(.search("wombat"), account: account, limit: 50).makeAsyncIterator()
        #expect(try await windows.next()?.rows.count == 1)

        for n in 1...10 { _ = try store.upsertMessages([wombat(n)], account: account, generation: 1) }
        _ = await sleeps.next()
        clock.advance(by: Self.interval)
        #expect(try await windows.next()?.rows.count == 11)
    }
}
