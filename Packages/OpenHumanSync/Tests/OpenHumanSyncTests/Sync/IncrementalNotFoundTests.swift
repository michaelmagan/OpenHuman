import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A message a history page announces can 404 from a Gmail replica that has not seen it yet. It must not be deleted or
// marked deleted on that answer alone, or the mail is lost until a full resync.
@Suite struct IncrementalNotFoundTests {
    private static let permanent = GmailError.badRequest(reason: "invalidArgument", message: "permanent")

    // A routine 404 is not a sync failure: it is skipped at once, history moves on, and the retry stores it
    @Test func aNewMessageAReplicaBehindDoesNotFindDoesNotFailThePollAndIsStoredOnTheNext() async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (lagging, thread) = await h.gmail.deliver(subject: "Just arrived")
        await h.gmail.failMessage(lagging, with: .notFound("messages/\(lagging)"))
        await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))

        try await h.syncer.sync(reason: "poll")

        #expect(try h.message(lagging) == nil)
        let newest = await h.gmail.currentHistoryID
        let status = try h.status()
        #expect(status.historyID == newest && status.consecutiveFailures == 0)
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.map(\.gmailID) == [lagging])
        #expect(failed.first?.errorCode == "not_proven_gone" && failed.first?.threadID == thread)
        #expect(failed.first?.skipped == true && failed.first?.skippedAt == nil)

        await h.gmail.failMessage(lagging, with: nil)
        await h.gmail.failThread(thread, with: nil)
        try await h.syncer.sync(reason: "poll")

        #expect(try h.message(lagging) != nil, "no deletion marker refuses it")
        #expect(try h.inbox().contains(thread))
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        #expect(try h.status().consecutiveFailures == 0)
    }

    @Test func aReplyTheThreadAnswerStillHoldsIsKept() async throws {
        let h = try SyncHarness()
        let threads = await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (lagging, _) = await h.gmail.deliver(subject: "Re: Seeded", threadID: threads[0])
        await h.gmail.failMessage(lagging, with: .notFound("messages/\(lagging)"))

        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(lagging) == nil)
        #expect(try h.store.syncFailedItems(account: h.account).map(\.gmailID) == [lagging])

        await h.gmail.failMessage(lagging, with: nil)
        try await h.syncer.sync(reason: "poll")
        #expect(try h.thread(threads[0])?.messages.map(\.gmailMessageID.rawValue).contains(lagging) == true)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    // A draft discarded in Gmail web: its add is on one history page and its delete on the next. The delete settles it
    // before anything is recorded, so sync neither holds nor lists it
    @Test func aMessageAddedAndDeletedOnALaterHistoryPageDoesNotHoldSync() async throws {
        let h = try SyncHarness(settings: SyncSettings(historyPageSize: 1))
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (discarded, thread) = await h.gmail.deliver(subject: "Discarded draft")
        await h.gmail.deleteMessagePermanently(discarded)
        await h.gmail.failMessage(discarded, with: .notFound("messages/\(discarded)"))
        await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))

        try await h.syncer.sync(reason: "poll")

        let newest = await h.gmail.currentHistoryID
        let status = try h.status()
        #expect(status.historyID == newest && status.consecutiveFailures == 0)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        #expect(try h.message(discarded) == nil)
    }

    // Spam purged after the app was offline: every add 404s on an early page and its delete is on a later one
    @Test func aBulkPurgeAcrossHistoryPagesDoesNotHoldSync() async throws {
        var settings = SyncSettings(historyPageSize: 2)
        settings.failedItemBurstLimit = 1
        let h = try SyncHarness(settings: settings)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        var purged: [String] = []
        for index in 0..<5 {
            let (id, thread) = await h.gmail.deliver(subject: "Offer \(index)")
            await h.gmail.failMessage(id, with: .notFound("messages/\(id)"))
            await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))
            purged.append(id)
        }
        for id in purged { await h.gmail.deleteMessagePermanently(id) }

        try await h.syncer.sync(reason: "poll")

        let newest = await h.gmail.currentHistoryID
        let status = try h.status()
        #expect(status.historyID == newest && status.consecutiveFailures == 0)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    // The same purge split across polls: the adds are recorded and skipped without counting toward the brake, and the
    // deletes on the next poll clear them
    @Test func aBulkPurgeAcrossPollsDoesNotTripTheBrake() async throws {
        var settings = SyncSettings()
        settings.failedItemBurstLimit = 1
        let h = try SyncHarness(settings: settings)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        var purged: [String] = []
        for index in 0..<5 {
            let (id, thread) = await h.gmail.deliver(subject: "Offer \(index)")
            await h.gmail.failMessage(id, with: .notFound("messages/\(id)"))
            await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))
            purged.append(id)
        }

        try await h.syncer.sync(reason: "poll")

        let firstNewest = await h.gmail.currentHistoryID
        let first = try h.status()
        #expect(first.historyID == firstNewest && first.consecutiveFailures == 0)
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.map(\.gmailID).sorted() == purged.sorted())
        #expect(failed.allSatisfy { $0.skipped })

        for id in purged { await h.gmail.deleteMessagePermanently(id) }
        try await h.syncer.sync(reason: "poll")

        let newest = await h.gmail.currentHistoryID
        let status = try h.status()
        #expect(status.historyID == newest && status.consecutiveFailures == 0)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    // Skipped at once, history moves past it; the retry of failed items stores it once Gmail finds it
    @Test func aSkippedNotFoundIsStoredByTheRetryOnceGmailFindsIt() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 1
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (lagging, thread) = await h.gmail.deliver(subject: "Slow replica")
        await h.gmail.failMessage(lagging, with: .notFound("messages/\(lagging)"))
        await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))

        try await h.syncer.sync(reason: "poll")
        let newest = await h.gmail.currentHistoryID
        #expect(try h.status().historyID == newest)
        #expect(try h.store.syncFailedItems(account: h.account).first?.skipped == true)
        #expect(try h.message(lagging) == nil)

        await h.gmail.failMessage(lagging, with: nil)
        await h.gmail.failThread(thread, with: nil)
        clock.advance(by: .seconds(301))
        try await h.syncer.sync(reason: "poll")

        #expect(try h.message(lagging) != nil)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
    }

    @Test func aRealDeletionArrivingThroughHistoryIsAppliedAndClearsTheEntry() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 1
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (doomed, thread) = await h.gmail.deliver(subject: "Deleted soon")
        await h.gmail.failMessage(doomed, with: .notFound("messages/\(doomed)"))
        await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).map(\.gmailID) == [doomed])

        await h.gmail.failMessage(doomed, with: nil)
        await h.gmail.failThread(thread, with: nil)
        await h.gmail.deleteMessagePermanently(doomed)
        try await h.syncer.sync(reason: "poll")

        #expect(try h.message(doomed) == nil && (try h.thread(thread)) == nil)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        let newest = await h.gmail.currentHistoryID
        #expect(try h.status().historyID == newest)
    }

    // Like a draft Gmail replaced while the page was read: a fresh thread answer has seen the announcing history and
    // lacks the message, and a fresh lookup does not find it, so it is gone and does not hold sync
    @Test func aMessageReplacedBeforeItsFetchIsProvenGoneAndDoesNotHoldSync() async throws {
        let h = try SyncHarness()
        let threads = await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (replaced, _) = await h.gmail.deliver(subject: "Version 1", threadID: threads[0])
        let replacement = Box<String>()
        let thread = threads[0]
        await h.gmail.afterNext(.listHistory) { g in
            g.deleteMessagePermanently(replaced)
            replacement.value = g.deliver(subject: "Version 2", threadID: thread).messageID
        }

        try await h.syncer.sync(reason: "poll")

        #expect(try h.message(replaced) == nil)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        try await h.syncer.sync(reason: "poll")
        let second = try #require(replacement.value)
        #expect(try h.message(second) != nil && (try h.message(replaced)) == nil)
        let newest = await h.gmail.currentHistoryID
        #expect(try h.status().historyID == newest)
    }

    // The thread of a new message failed and is retried later; a 404 then may come from a replica that has not seen
    // the thread yet, and there is no answer to hold its rows to, so they are kept
    @Test func aThreadNotFoundOnItsRetryKeepsItsMessages() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 1
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (first, thread) = await h.gmail.deliver(subject: "Plans")
        await h.gmail.failThread(thread, with: .server(status: 500, message: nil))
        try await h.syncer.sync(reason: "poll")
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.map(\.gmailID) == [thread] && failed.first?.kind == .thread)
        #expect(try h.message(first) != nil)

        await h.gmail.failThread(thread, with: .notFound("threads/\(thread)"))
        clock.advance(by: .seconds(301))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(first) != nil, "a thread 404 alone does not delete its rows")
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)

        await h.gmail.failThread(thread, with: nil)
        await h.gmail.deleteMessagePermanently(first)
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(first) == nil, "the real deletion arrives through history")
    }

    // A thread 404 is not proof its messages are gone, however long the thread has failed: Gmail put this message in
    // another thread, so the old one answers 404 while the message itself is still there. Its row stays, and no
    // deletion marker refuses a later copy of it
    @Test func aThreadFailingForOverAnHourWhoseMessageMovedKeepsItOnA404() async throws {
        let clock = InstantClock(now: testNow)
        var settings = SyncSettings()
        settings.failedItemAttempts = 1
        let h = try SyncHarness(settings: settings, clock: clock)
        await h.gmail.seedInbox(count: 1)
        try await h.syncer.sync(reason: "launch")
        let (moved, thread) = await h.gmail.deliver(subject: "Plans")
        await h.gmail.failThread(thread, with: .server(status: 500, message: nil))
        try await h.syncer.sync(reason: "poll")
        let failed = try h.store.syncFailedItems(account: h.account)
        #expect(failed.map(\.gmailID) == [thread] && failed.first?.kind == .thread)
        #expect(try h.message(moved) != nil)

        await h.gmail.moveMessage(moved, toThread: "rethreaded")
        await h.gmail.failThread(thread, with: nil)
        clock.advance(by: .seconds(3_601))
        try await h.syncer.sync(reason: "poll")

        #expect(try h.message(moved) != nil, "a thread 404 alone does not delete its rows")
        let copy = try await h.gmail.getMessage(id: moved, format: .metadata, metadataHeaders: [], priority: .sync)
        let stale = try GmailMapper.messageUpsert(copy, includeBody: false)
        let result = try h.store.upsertMessages([stale], account: h.account, generation: 1)
        #expect(result.skippedTombstoned == 0, "no deletion marker was written")
        #expect(try h.message(moved) != nil)
    }

    // A message skipped at once is usually new mail; it is retried before old failures that fell due together
    @Test func freshFailuresAreRetriedBeforeOldOnes() {
        let old = SyncFailedItem(kind: .message, gmailID: "old", attempts: 5, errorCode: "server",
                                 firstFailedAt: testNow, lastFailedAt: testNow, skipped: true)
        let older = SyncFailedItem(kind: .message, gmailID: "older", attempts: 5, errorCode: "server",
                                   firstFailedAt: testNow, lastFailedAt: testNow.addingTimeInterval(-60), skipped: true)
        let fresh = SyncFailedItem(kind: .message, gmailID: "fresh", attempts: 1, errorCode: "not_proven_gone",
                                   firstFailedAt: testNow, lastFailedAt: testNow.addingTimeInterval(600), skipped: true)
        let order = [old, fresh, older].sorted(by: AccountSyncer.retriesBefore).map(\.gmailID)
        #expect(order == ["fresh", "older", "old"])
    }

    // An item retired in an earlier settle that fails again stays retired with the failure recorded, instead of coming
    // back unskipped in both lists to hold history
    @Test func anItemRetiredEarlierThatFailsAgainStaysRetired() async throws {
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
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        #expect(try h.store.syncRetiredItems(account: h.account).map(\.gmailID) == [bad])

        clock.advance(by: .seconds(60))
        await h.gmail.modifyLabels(messageID: bad, add: ["STARRED"])
        try await h.syncer.sync(reason: "poll")

        let newest = await h.gmail.currentHistoryID
        let status = try h.status()
        #expect(status.historyID == newest && status.consecutiveFailures == 0)
        #expect(try h.store.syncFailedItems(account: h.account).isEmpty)
        let retired = try h.store.syncRetiredItems(account: h.account)
        #expect(retired.map(\.gmailID) == [bad])
        #expect(retired.first?.attempts == 3 && retired.first?.lastFailedAt == clock.now)
    }
}
