import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct SyncHoldTests {
    private static let permanent = GmailError.badRequest(reason: "invalidArgument", message: "permanent")

    @Test func theDefaultCapNeverBindsBeforeTheBurstBrake() {
        let settings = SyncSettings()
        let windows = settings.failedItemRetireAfter.timeInterval / settings.failedItemBurstWindow.timeInterval
        let bound = settings.failedItemBurstLimit * Int(windows.rounded(.up))
        #expect(settings.failedItemCap >= bound)
    }

    // The cap here is exactly what the brake allows (one skip a day, kept two days): a new failure each day never
    // holds sync, because the oldest item retires before the list is counted
    @Test func aDailyBadMessageNeverHoldsSyncWhenTheCapMatchesTheBrake() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 1
        settings.failedItemBurstLimit = 1
        settings.failedItemRetireAfter = .seconds(2 * 86_400)
        settings.failedItemCap = 2
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        var bad: [String] = []
        for day in 0..<4 {
            if day > 0 { clock.advance(by: .seconds(86_401)) }
            let (id, _) = await h.gmail.deliver(subject: "Never loads \(day)", labels: ["CATEGORY_UPDATES"])
            let (good, _) = await h.gmail.deliver(subject: "Fine \(day)")
            await h.gmail.failMessage(id, with: Self.permanent)
            bad.append(id)

            try await h.syncer.sync(reason: "poll")

            let newest = await h.gmail.currentHistoryID
            let status = try h.status()
            #expect(status.historyID == newest && status.consecutiveFailures == 0, "day \(day)")
            #expect(try h.message(good) != nil, "day \(day)")
        }
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(Set(failed.map(\.gmailID)) == Set(bad.suffix(2)) && failed.allSatisfy(\.skipped))
        let retired = try h.store.syncRetiredItems(account: h.account)
        #expect(Set(retired.map(\.gmailID)) == Set(bad.prefix(2)))
        #expect(retired.allSatisfy { $0.retiredAt != nil && $0.errorCode == "bad_request:invalidArgument" })
    }

    // A label change on a skipped item brings it back in a history page on the day it retires: it retires and fails
    // in the same batch, and must stay retired instead of coming back unskipped to hold history
    @Test func anItemThatRetiresAndFailsInTheSameBatchStaysRetired() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 2
        settings.failedItemRetireAfter = .seconds(86_400)
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (bad, _) = await h.gmail.deliver(subject: "Never loads")
        await h.gmail.failMessage(bad, with: Self.permanent)
        await #expect(throws: Self.permanent) { try await h.syncer.sync(reason: "poll") }
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).first?.skipped == true)

        clock.advance(by: .seconds(86_401))
        await h.gmail.modifyLabels(messageID: bad, add: ["STARRED"])
        try await h.syncer.sync(reason: "poll")

        let newest = await h.gmail.currentHistoryID
        let status = try h.status()
        #expect(status.historyID == newest && status.consecutiveFailures == 0)
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.isEmpty)
        let retired = try h.store.syncRetiredItems(account: h.account)
        #expect(retired.map(\.gmailID) == [bad])
        #expect(retired.first?.attempts == 3 && retired.first?.lastFailedAt == clock.now)

        clock.advance(by: .seconds(60))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    @Test func aRetiredItemCanBeFetchedAgain() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 1
        settings.failedItemRetireAfter = .seconds(86_400)
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (bad, thread) = await h.gmail.deliver(subject: "A later version reads this")
        await h.gmail.failMessage(bad, with: Self.permanent)
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).first?.skipped == true)

        clock.advance(by: .seconds(86_401))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        let retired = try h.store.syncRetiredItems(account: h.account)
        #expect(retired.map(\.gmailID) == [bad] && retired.first?.retiredAt == clock.now)
        #expect(try h.message(bad) == nil)

        await h.gmail.failMessage(bad, with: nil)
        let added = try await h.syncer.fetchRetiredItemsAgain()
        #expect(added == 1)
        #expect(try h.store.syncRetiredItems(account: h.account).isEmpty)
        let back = try #require(try h.store.syncFailedItems(account: h.account).first)
        #expect(back.gmailID == bad && back.skipped && back.skippedAt == nil && back.threadID == thread)

        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(bad) != nil)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        let none = try await h.syncer.fetchRetiredItemsAgain()
        #expect(none == 0)
    }

    @Test func aResyncThatStopsOnAFailingInboxThreadDoesNotStartAgainOnEveryPoll() async throws {
        let clock = InstantClock(now: testNow)
        let h = try SyncHarness(clock: clock)
        await h.gmail.seedInbox(count: 3)
        let (poisonMessage, poison) = await h.gmail.deliver(subject: "Gmail fails on this thread")
        try await h.syncer.sync(reason: "launch")
        await h.gmail.failThread(poison, with: .server(status: 500, message: nil))
        await h.gmail.expireAllHistory()

        await #expect(throws: GmailError.server(status: 500, message: nil)) { try await h.syncer.sync(reason: "poll") }
        var status = try h.status()
        let bootstrap = await h.gmail.currentHistoryID
        #expect(status.generation == 2 && status.phase == .inboxReady && status.historyID == bootstrap)
        #expect(try h.store.syncFailedItems(account: h.account).map(\.gmailID) == [poison])

        for _ in 0..<3 {
            let report = try await h.syncer.sync(reason: "poll")
            #expect(report.kind == "incremental")
        }
        status = try h.status()
        #expect(status.generation == 2 && status.consecutiveFailures == 0)
        #expect(try h.message(poisonMessage) != nil, "its rows are kept while Gmail fails on it")

        await h.gmail.failThread(poison, with: nil)
        clock.advance(by: .seconds(301))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        #expect(try h.status().generation == 2)
    }

    @Test func aNotFoundFromAReplicaBehindDoesNotDeleteDuringTheBodyDownload() async throws {
        var settings = backfillSettings()
        settings.prefetchFullBodies = 0
        let h = try SyncHarness(settings: settings)
        let (lagging, thread) = await h.gmail.deliver(subject: "Just arrived", date: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(try h.message(lagging)?.bodyState == .metadataOnly)
        await h.gmail.failMessage(lagging, with: .notFound("messages/\(lagging)"))
        await h.gmail.resetAccounting()

        #expect(await h.syncer.runBackfill() == .complete)
        #expect(try h.message(lagging)?.bodyState == .metadataOnly, "the thread still holds it, so it is not deleted")
        #expect(try h.thread(thread) != nil)
        let checks = await h.gmail.callCount(.getThread)
        #expect(checks >= 1, "the 404 was checked against a fresh thread answer")

        await h.gmail.failMessage(lagging, with: nil)
        await h.syncer.bodySettingsChanged()
        #expect(await h.syncer.runBackfill() == .complete)
        #expect(try h.message(lagging)?.bodyState == .stored)
    }

    @Test func aMessageTheThreadAnswerNoLongerHoldsIsDeletedDuringTheBodyDownload() async throws {
        var settings = backfillSettings()
        settings.prefetchFullBodies = 0
        let h = try SyncHarness(settings: settings)
        let (first, thread) = await h.gmail.deliver(subject: "Plans", date: testNow.addingTimeInterval(-7_200))
        let (reply, _) = await h.gmail.deliver(subject: "Re: Plans", threadID: thread,
                                               date: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        await h.gmail.deleteMessagePermanently(first)

        #expect(await h.syncer.runBackfill() == .complete)
        #expect(try h.message(first) == nil, "the answer has seen its history and no longer holds it")
        #expect(try h.message(reply)?.bodyState == .stored)
    }
}
