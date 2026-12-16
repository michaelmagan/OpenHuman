import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct SyncNeverStallsTests {
    @Test func aMessageGmailKeepsFailingOnIsSkippedAfterThreeRunsAndRetriedLater() async throws {
        let clock = InstantClock(now: testNow)
        let h = try SyncHarness(clock: clock)
        await h.gmail.seedInbox(count: 2)
        try await h.syncer.sync(reason: "launch")
        let start = try h.status().historyID
        let (poison, _) = await h.gmail.deliver(subject: "Gmail fails on this one")
        let (first, _) = await h.gmail.deliver(subject: "Later 1")
        let (second, _) = await h.gmail.deliver(subject: "Later 2")
        await h.gmail.failMessage(poison, with: .server(status: 500, message: "backendError"))

        for run in 1...2 {
            await #expect(throws: GmailError.server(status: 500, message: "backendError")) {
                try await h.syncer.sync(reason: "poll")
            }
            #expect(try h.status().historyID == start)
            #expect(try h.store.syncFailedItems(account: h.account).map(\.attempts) == [run])
        }
        try await h.syncer.sync(reason: "poll")

        var status = try h.status()
        #expect(status.historyID == (await h.gmail.currentHistoryID) && status.consecutiveFailures == 0)
        #expect(try h.message(first) != nil && h.message(second) != nil && h.message(poison) == nil)
        var failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.count == 1)
        #expect(failed.first?.kind == .message && failed.first?.gmailID == poison)
        #expect(failed.first?.attempts == 3 && failed.first?.skipped == true && failed.first?.errorCode == "server_500")

        clock.advance(by: .seconds(301))
        try await h.syncer.sync(reason: "poll")
        failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.first?.attempts == 4 && failed.first?.skipped == true)
        #expect(try h.status().consecutiveFailures == 0 && h.message(poison) == nil)

        await h.gmail.failMessage(poison, with: nil)
        clock.advance(by: .seconds(599))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(poison) == nil)
        clock.advance(by: .seconds(2))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(poison) != nil)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        #expect(try h.inbox() == (try await h.serverInbox()))
        status = try h.status()
        #expect(status.historyID == (await h.gmail.currentHistoryID))
    }

    @Test func anItemThatSucceedsOnARetryIsForgotten() async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (flaky, _) = await h.gmail.deliver(subject: "Flaky")
        await h.gmail.failMessage(flaky, with: .server(status: 503, message: nil))
        await #expect(throws: GmailError.self) { try await h.syncer.sync(reason: "poll") }
        #expect(try h.store.syncFailedItems(account: h.account).map(\.attempts) == [1])
        await h.gmail.failMessage(flaky, with: nil)
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(flaky) != nil)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    @Test func accountErrorsHoldHistoryButManyFailingItemsDoNot() async throws {
        var settings = SyncSettings()
        settings.failedItemCap = 1
        let h = try SyncHarness(settings: settings)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let start = try h.status().historyID
        let (limited, _) = await h.gmail.deliver(subject: "Rate limited")
        await h.gmail.failMessage(limited, with: .rateLimited(retryAfter: nil))
        for _ in 0..<4 {
            await #expect(throws: GmailError.rateLimited(retryAfter: nil)) { try await h.syncer.sync(reason: "poll") }
        }
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        #expect(try h.status().historyID == start)

        await h.gmail.failMessage(limited, with: nil)
        let (bad1, _) = await h.gmail.deliver(subject: "Bad 1")
        let (bad2, _) = await h.gmail.deliver(subject: "Bad 2")
        await h.gmail.failMessage(bad1, with: .server(status: 500, message: nil))
        await h.gmail.failMessage(bad2, with: .server(status: 500, message: nil))
        for _ in 0..<2 {
            await #expect(throws: GmailError.server(status: 500, message: nil)) { try await h.syncer.sync(reason: "poll") }
        }
        #expect(try h.status().historyID == start)
        try await h.syncer.sync(reason: "poll")

        // Past the cap the list drops its oldest skipped item instead of holding history
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.count == 1 && failed.allSatisfy(\.skipped))
        #expect(try h.status().historyID == (await h.gmail.currentHistoryID) && h.message(limited) != nil)
    }

    @Test func twoHundredPermanentFailuresDoNotStallTheNextNewMessage() async throws {
        let clock = InstantClock(now: testNow)
        let h = try SyncHarness(clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        var poisoned: Set<String> = []
        for n in 0..<200 {
            let (id, _) = await h.gmail.deliver(subject: "Never maps \(n)", labels: ["CATEGORY_UPDATES"])
            await h.gmail.failMessage(id, with: .badRequest(reason: "invalidArgument", message: "permanent"))
            poisoned.insert(id)
        }
        for _ in 0..<2 { await #expect(throws: GmailError.self) { try await h.syncer.sync(reason: "poll") } }
        try await h.syncer.sync(reason: "poll")
        var failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.count == 200 && failed.allSatisfy(\.skipped) && Set(failed.map(\.gmailID)) == poisoned)

        // Months later the same 200 still fail; a new failing message and a good one arrive
        clock.advance(by: .seconds(20 * 86_400))
        let (fresh, _) = await h.gmail.deliver(subject: "Also never maps")
        let (good, _) = await h.gmail.deliver(subject: "Fine")
        await h.gmail.failMessage(fresh, with: .badRequest(reason: "invalidArgument", message: "permanent"))
        for _ in 0..<2 { await #expect(throws: GmailError.self) { try await h.syncer.sync(reason: "poll") } }
        try await h.syncer.sync(reason: "poll")

        let status = try h.status()
        #expect(status.historyID == (await h.gmail.currentHistoryID) && status.consecutiveFailures == 0)
        #expect(try h.message(good) != nil && h.message(fresh) == nil)
        failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.count == 201 && failed.first { $0.gmailID == fresh }?.skipped == true)

        // Items that keep failing are retired instead of being kept and retried for ever
        clock.advance(by: .seconds(11 * 86_400))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).map(\.gmailID) == [fresh])
        let (later, _) = await h.gmail.deliver(subject: "After the retirement")
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(later) != nil && h.status().historyID == (await h.gmail.currentHistoryID))
    }

    @Test func aMessageWithoutThreadHistoryOrDateIsStoredFromItsContext() async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let date = mailStart.addingTimeInterval(86_400)
        let (bare, thread) = await h.gmail.deliver(subject: "Bare", date: date)
        await h.gmail.omitFields([.threadId, .historyId, .internalDate], ofMessage: bare)

        try await h.syncer.sync(reason: "poll")

        let stored = try #require(try h.message(bare))
        #expect(stored.date == date)
        #expect(try h.thread(thread)?.messages.map(\.gmailMessageID.rawValue) == [bare])
        #expect(try h.status().historyID == (await h.gmail.currentHistoryID))
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    @Test func aThreadGmailKeepsFailingOnDoesNotStopTheBackfill() async throws {
        let clock = InstantClock(now: testNow)
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100), clock: clock)
        let seeded = await h.gmail.seedMailbox(count: 30, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        let poison = seeded.threads[5]
        #expect(seeded.archived.contains(poison) && !seeded.starred.contains(poison))
        await h.gmail.failThread(poison, with: .server(status: 500, message: nil))

        #expect(await h.syncer.runBackfill() == .stopped("server_500"))
        #expect(await h.syncer.runBackfill() == .stopped("server_500"))
        #expect(await h.syncer.runBackfill() == .complete)

        #expect(try h.status().backfillComplete)
        let poisonMessages = Set(await h.gmail.messageIDs(inThread: poison))
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages.subtracting(poisonMessages))
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.map(\.gmailID) == [poison] && failed.first?.kind == .thread && failed.first?.skipped == true)

        await h.gmail.failThread(poison, with: nil)
        clock.advance(by: .seconds(301))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    @Test func aResyncKeepsWhatGmailStillFailsOn() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100))
        let seeded = await h.gmail.seedMailbox(count: 30, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        let poison = seeded.threads[5]
        let poisonMessages = Set(await h.gmail.messageIDs(inThread: poison))
        #expect(try h.localMessages(among: poisonMessages) == poisonMessages)
        await h.gmail.failThread(poison, with: .server(status: 500, message: nil))
        await h.gmail.expireAllHistory()

        try await h.syncer.sync(reason: "launch")
        #expect(try h.status().generation == 2)
        #expect(await h.syncer.runBackfill() == .stopped("server_500"))
        #expect(await h.syncer.runBackfill() == .stopped("server_500"))
        #expect(await h.syncer.runBackfill() == .complete)

        #expect(try h.localMessages(among: poisonMessages) == poisonMessages)
        #expect(try h.store.syncFailedItems(account: h.account).first?.skipped == true)
    }

    @Test func aResyncKeepsTrashAndSpamThreadsAndTheirPendingOps() async throws {
        let h = try SyncHarness(settings: backfillSettings())
        await h.gmail.seedInbox(count: 3)
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        let (trashed, trashThread) = await h.gmail.deliver(subject: "To trash")
        let (spam, spamThread) = await h.gmail.deliver(subject: "To spam")
        try await h.syncer.sync(reason: "poll")
        await h.gmail.modifyLabels(messageID: trashed, add: ["TRASH"], remove: ["INBOX"])
        await h.gmail.modifyLabels(messageID: spam, add: ["SPAM"], remove: ["INBOX"])
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(trashed)?.inTrash == true && h.message(spam)?.inSpam == true)
        let spamRef = try #require(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(spamThread)))
        let receipt = try h.store.apply(.markNotSpam([spamRef]), origin: .app)
        #expect(!receipt.operationIDs.isEmpty)

        await h.gmail.expireAllHistory()
        let report = try await h.syncer.sync(reason: "launch")
        #expect(report.kind == "full_resync")
        #expect(await h.syncer.runBackfill() == .complete)

        #expect(try h.status().generation == 2 && h.status().backfillComplete)
        #expect(try h.message(trashed)?.inTrash == true)
        #expect(try h.thread(trashThread) != nil && h.message(spam) != nil)
        let pending = try h.store.operations(account: h.account, statuses: [.pending], limit: 10)
        #expect(Set(receipt.operationIDs).isSubset(of: Set(pending.map(\.id))))
        #expect(try h.store.sweepGeneration(account: h.account, olderThan: 2, newerThan: nil) == 0)
    }

    @Test func moreThanAPageOfMailInOneSecondIsAllStoredAndSurvivesAResync() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100))
        let second = testNow.addingTimeInterval(-7_200)
        for n in 0..<250 {
            await h.gmail.deliver(subject: "Imported \(n)", labels: ["CATEGORY_UPDATES"], date: second)
        }
        for n in 1...3 {
            await h.gmail.deliver(subject: "Older \(n)", labels: ["CATEGORY_UPDATES"],
                                  date: second.addingTimeInterval(-3_600 * Double(n)))
        }
        await h.gmail.deliver(subject: "Newest", date: testNow.addingTimeInterval(-600))
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(serverMessages.count == 254)

        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)

        await h.gmail.expireAllHistory()
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        #expect(try h.status().generation == 2)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
    }

    @Test func theEndOfTheBackfillKeepsFreshTombstones() async throws {
        // Why: tombstones carry the store's wall-clock time; a sync clock an hour ahead makes every one of them older
        // than "now" without being older than the retention
        let clock = InstantClock(now: Date().addingTimeInterval(3_600))
        let h = try SyncHarness(settings: backfillSettings(), clock: clock)
        let threads = await h.gmail.seedInbox(count: 2)
        try await h.syncer.sync(reason: "launch")
        let victim = try #require(await h.gmail.messageIDs(inThread: threads[0]).first)
        let copy = try await h.gmail.getMessage(id: victim, format: .metadata, metadataHeaders: [], priority: .sync)
        let stale = try GmailMapper.messageUpsert(copy, includeBody: false)
        await h.gmail.deleteMessagePermanently(victim)
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(victim) == nil)

        #expect(await h.syncer.runBackfill() == .complete)
        let result = try h.store.upsertMessages([stale], account: h.account, generation: 1)

        #expect(result.skippedTombstoned == 1)
        #expect(try h.message(victim) == nil)
    }
}
