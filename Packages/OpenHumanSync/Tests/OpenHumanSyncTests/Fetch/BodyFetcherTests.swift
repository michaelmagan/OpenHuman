import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct BodyFetcherTests {
    private func harness() throws -> SyncHarness {
        try SyncHarness(settings: SyncSettings(prefetchFullBodies: 0))
    }

    @Test func openedThreadGetsItsBodiesInOneThreadFetch() async throws {
        let h = try harness()
        let (first, thread) = await h.gmail.deliver(subject: "Hi", body: "First text", html: "<p>First</p>")
        let (second, _) = await h.gmail.deliver(subject: "Re: Hi", body: "Second text", threadID: thread)
        try await h.syncer.sync(reason: "launch")
        #expect(try h.message(first)?.bodyState == .metadataOnly)
        await h.gmail.resetAccounting()

        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        let ref = try #require(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(thread)))
        #expect(try await fetcher.ensureBodies(thread: ref.rowID) == 2)
        #expect(await h.gmail.callLog == [.getThread])
        let m1 = try #require(try h.message(first)), m2 = try #require(try h.message(second))
        #expect(m1.bodyState == .stored && m2.bodyState == .stored)
        #expect(try h.store.body(m1.id)?.html == "<p>First</p>" && (try h.store.body(m2.id))?.text == "Second text")
        #expect(try await fetcher.ensureBodies(thread: ref.rowID) == 0)
        #expect(await h.gmail.callLog == [.getThread])
    }

    @Test func singleMessageUsesMessagesGetAndAGoneMessageLeavesThroughHistory() async throws {
        let h = try harness()
        let (only, thread) = await h.gmail.deliver(subject: "Solo", body: "Solo body")
        let (doomed, doomedThread) = await h.gmail.deliver(subject: "Doomed")
        try await h.syncer.sync(reason: "launch")
        await h.gmail.resetAccounting()
        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        let ref = try #require(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(thread)))
        #expect(try await fetcher.ensureBodies(thread: ref.rowID) == 1)
        #expect(try await h.gmail.callLog == [.getMessage] && h.message(only)?.bodyState == .stored)

        await h.gmail.deleteMessagePermanently(doomed)
        let fetched = try await fetcher.ensureBody(GmailMessageID(doomed))
        #expect(fetched == false)
        // A 404 alone may come from a replica behind; the deletion arrives through history
        #expect(try h.message(doomed) != nil)
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(doomed) == nil && (try h.thread(doomedThread)) == nil)
    }

    @Test func aNotFoundFromAReplicaBehindKeepsTheMessage() async throws {
        let h = try harness()
        let (lagging, _) = await h.gmail.deliver(subject: "Just arrived")
        try await h.syncer.sync(reason: "launch")
        await h.gmail.failMessage(lagging, with: .notFound("messages/\(lagging)"))
        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        let fetched = try await fetcher.ensureBody(GmailMessageID(lagging))
        #expect(fetched == false)
        #expect(try h.message(lagging)?.bodyState == .metadataOnly)

        await h.gmail.failMessage(lagging, with: nil)
        let again = try await fetcher.ensureBody(GmailMessageID(lagging))
        let laggingState = try h.message(lagging)?.bodyState
        #expect(again && laggingState == .stored)
    }

    @Test func aThreadAnswerDeletesOnlyTheMessagesItHasSeen() async throws {
        let h = try harness()
        let (first, thread) = await h.gmail.deliver(subject: "Plans")
        let (second, _) = await h.gmail.deliver(subject: "Re: Plans", threadID: thread)
        let (third, _) = await h.gmail.deliver(subject: "Re: Re: Plans", threadID: thread)
        try await h.syncer.sync(reason: "launch")
        await h.gmail.deleteMessagePermanently(first)
        await h.gmail.deleteMessagePermanently(third)
        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        let ref = try #require(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(thread)))

        let stored = try await fetcher.ensureBodies(thread: ref.rowID)

        let secondState = try h.message(second)?.bodyState
        #expect(stored == 1 && secondState == .stored)
        #expect(try h.message(first) == nil, "older than the answer's history: deleted")
        #expect(try h.message(third) != nil, "newer than the answer's history: it may not have seen it yet")
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(third) == nil, "history brings the deletion")
    }

    @Test func aRateLimitOnTheDeletionCheckDoesNotFailTheOpen() async throws {
        let h = try harness()
        let (first, thread) = await h.gmail.deliver(subject: "Plans")
        let (second, _) = await h.gmail.deliver(subject: "Re: Plans", threadID: thread)
        let (third, _) = await h.gmail.deliver(subject: "Re: Re: Plans", threadID: thread)
        try await h.syncer.sync(reason: "launch")
        await h.gmail.deleteMessagePermanently(first)
        await h.gmail.failNext(.getMessage, with: .rateLimited(retryAfter: nil))
        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        let ref = try #require(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(thread)))

        let stored = try await fetcher.ensureBodies(thread: ref.rowID)

        #expect(stored == 2)
        #expect(try h.message(second)?.bodyState == .stored && (try h.message(third))?.bodyState == .stored)
        #expect(try h.message(first) != nil, "not confirmed gone, so kept until history says so")
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(first) == nil)
    }

    @Test func aMessageGmailMovedToAnotherThreadIsKept() async throws {
        let h = try harness()
        let (moved, thread) = await h.gmail.deliver(subject: "Plans")
        let (reply, _) = await h.gmail.deliver(subject: "Re: Plans", threadID: thread)
        let (_, other) = await h.gmail.deliver(subject: "Other")
        try await h.syncer.sync(reason: "launch")
        await h.gmail.moveMessage(moved, toThread: other)
        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        let ref = try #require(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(thread)))

        let stored = try await fetcher.ensureBodies(thread: ref.rowID)

        let replyState = try h.message(reply)?.bodyState
        #expect(stored == 1 && replyState == .stored)
        #expect(try h.message(moved) != nil, "its old thread lacks it, but Gmail still has it")

        let checked = try await BodyFetcher.deleteIfProvenGone([GmailMessageID(moved)], account: h.account,
                                                               store: h.store, api: h.gmail, priority: .backfill,
                                                               log: Log(.sync))
        #expect(checked.deleted == 0 && checked.kept == [GmailMessageID(moved)])
        #expect(try h.message(moved) != nil)
    }
}
