import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanSync

@Suite struct ResyncTests {
    @Test func expiredHistoryTriggersAFullResyncThatRepairsTheInbox() async throws {
        let h = try SyncHarness()
        let threads = await h.gmail.seedInbox(count: 8)
        let (reply, _) = await h.gmail.deliver(subject: "Re", threadID: threads[6])
        try await h.syncer.sync(reason: "launch")
        #expect(try h.inbox().count == 8 && (try h.status()).generation == 1)

        await h.gmail.simulateWebArchive(threadID: threads[0])
        let gone = await h.gmail.messageIDs(inThread: threads[1])[0]
        await h.gmail.deleteMessagePermanently(gone)
        await h.gmail.deleteMessagePermanently(reply)
        let (_, fresh) = await h.gmail.deliver(subject: "During the gap")
        await h.gmail.expireAllHistory()
        await h.gmail.resetAccounting()

        let report = try await h.syncer.sync(reason: "launch")

        #expect(report.kind == "full_resync")
        let status = try h.status()
        #expect(status.phase == .inboxReady && status.generation == 2 && status.consecutiveFailures == 0)
        #expect(status.historyID == (await h.gmail.currentHistoryID))
        let historyCalls = await h.gmail.callCount(.listHistory), listCalls = await h.gmail.callCount(.listThreads)
        #expect(historyCalls == 1 && listCalls == 1)
        #expect(await h.gmail.callCount(.getThread) == 9)
        let inbox = try h.inbox()
        #expect(inbox == (try await h.serverInbox()))
        #expect(inbox.first == fresh && !inbox.contains(threads[0]) && !inbox.contains(threads[1]))
        #expect(try h.message(gone) == nil && (try h.message(reply)) == nil)
        #expect(try h.thread(threads[6])?.messages.count == 1)
        let log = try h.store.syncLog(account: h.account, limit: 5)
        #expect(log.first?.kind == "full_resync" && log.first?.outcome == "ok")

        await h.gmail.deliver(subject: "After")
        let next = try await h.syncer.sync(reason: "poll")
        #expect(next.kind == "incremental" && next.added == 1)
    }

    @Test func anInterruptedResyncStartsOverWithANewGeneration() async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 3)
        try await h.syncer.sync(reason: "launch")
        await h.gmail.expireAllHistory()
        await h.gmail.failNext(.listThreads, with: .transport(.notConnected))
        await #expect(throws: GmailError.transport(.notConnected)) { try await h.syncer.sync(reason: "poll") }
        var status = try h.status()
        #expect(status.phase == .resyncRequired && status.generation == 2 && status.consecutiveFailures == 1)
        try await h.syncer.sync(reason: "poll")
        status = try h.status()
        #expect(status.phase == .inboxReady && status.generation == 3 && status.consecutiveFailures == 0)
        #expect(try h.inbox() == (try await h.serverInbox()))
    }

    @Test func afterAResyncTheWalkSweepsWhatGmailNoLongerHas() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100))
        let seeded = await h.gmail.seedMailbox(count: 300, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        let keep = try #require(try h.fullInbox().last)
        let receipt = try h.store.apply(.archive([keep.ref]), origin: .app)

        let lost = try #require(await h.gmail.messageIDs(inThread: seeded.threads[10]).first)
        #expect(try h.message(lost) != nil)
        await h.gmail.deleteMessagePermanently(lost)
        await h.gmail.expireAllHistory()

        let report = try await h.syncer.sync(reason: "launch")
        #expect(try report.kind == "full_resync" && h.status().generation == 2)
        #expect(try h.message(lost) != nil)
        #expect(await h.syncer.runBackfill() == .complete)
        let status = try h.status()
        #expect(status.backfillComplete && status.phase == .incremental && status.generation == 2)
        #expect(try h.message(lost) == nil)
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(try h.store.sweepGeneration(account: h.account, olderThan: 2, newerThan: nil) == 0)
        let pending = try h.store.operations(account: h.account, statuses: [.pending], limit: 10)
        #expect(Set(pending.map(\.id)) == Set(receipt.operationIDs) && !receipt.operationIDs.isEmpty)
        #expect(try !h.fullInbox().contains { $0.ref == keep.ref })
        let log = try h.store.syncLog(account: h.account, limit: 10)
        #expect(log.contains { $0.kind == "backfill" && $0.detail == "all_mail_resync" && $0.deleted >= 1 })
    }

    @Test func aHistory404DuringTheWalkRestartsTheBackfillInTheNewGeneration() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100), recording: true)
        let recorder = try #require(h.recorder)
        let seeded = await h.gmail.seedMailbox(count: 300, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        let syncer = h.syncer, gmail = h.gmail
        let lost = try #require(await gmail.messageIDs(inThread: seeded.threads[10]).first)
        recorder.setHook { call, n in
            guard call.method == .listMessages, n == 2 else { return }
            await gmail.deleteMessagePermanently(lost)
            await gmail.expireAllHistory()
            _ = try? await syncer.sync(reason: "poll")
        }
        #expect(await h.syncer.runBackfill() == .cancelled)
        #expect(try h.status().generation == 2 && h.status().phase == .inboxReady)
        recorder.setHook(nil)
        #expect(await h.syncer.runBackfill() == .complete)
        let status = try h.status()
        #expect(status.backfillComplete && status.generation == 2)
        #expect(try h.message(lost) == nil)
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(Set(try h.fullInbox().map(\.ref.gmailThreadID.rawValue)) == Set(try await serverThreads(h.gmail, label: "INBOX")))
    }

    @Test func aReplyStoredWhileTheResyncWalkWaitsOnGmailSurvivesTheSweep() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100), recording: true)
        let recorder = try #require(h.recorder)
        let seeded = await h.gmail.seedMailbox(count: 30, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        // Why: an archived thread is fetched only by the walk, which sweeps after a resync
        let target = seeded.threads[5]
        #expect(seeded.archived.contains(target) && !seeded.starred.contains(target))
        let original = Set(await h.gmail.messageIDs(inThread: target))
        await h.gmail.expireAllHistory()
        #expect(try await h.syncer.sync(reason: "launch").kind == "full_resync")

        let syncer = h.syncer, gmail = h.gmail
        let arrived = Box<String>()
        recorder.setAfterThreadsHook { call, _ in
            guard call.priority == .backfill, arrived.value == nil,
                  call.query?.split(separator: ",").contains(Substring(target)) == true else { return }
            // The walk's answer for the thread is already read; the reply lands and is synced before it is processed
            let (reply, _) = await gmail.deliver(from: "Bo Example <bo@example.com>", subject: "Re: Seeded 5",
                                                 body: "Arrived during the resync.", threadID: target)
            _ = try? await syncer.sync(reason: "poll")
            arrived.value = reply
        }
        #expect(await h.syncer.runBackfill() == .complete)
        recorder.setAfterThreadsHook(nil)

        let reply = try #require(arrived.value)
        #expect(try h.message(reply) != nil)
        #expect(Set(try #require(try h.thread(target)).messages.map(\.gmailMessageID.rawValue)) == original.union([reply]))
        try await h.syncer.sync(reason: "poll")
        #expect(try h.message(reply) != nil)
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(try h.status().generation == 2 && h.status().backfillComplete)
    }

    @Test func aRowStoredInTheResyncThatTheWalkAnswerHasNotSeenSurvivesTheSweep() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100))
        let seeded = await h.gmail.seedMailbox(count: 30, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        let target = seeded.threads[5]
        #expect(seeded.archived.contains(target) && !seeded.starred.contains(target))
        await h.gmail.expireAllHistory()
        #expect(try await h.syncer.sync(reason: "launch").kind == "full_resync")
        let generation = try h.status().generation
        let newest = (await h.gmail.currentHistoryID).rawValue

        // A sent copy the drainer stored in this generation just before the walk asked for the thread, which Gmail's
        // answer does not list yet (its history is newer than the thread's), and a row the answer has seen go. The
        // drainer stores a sent copy with its body, so the body pass does not ask Gmail for it again
        _ = try h.store.upsertMessages([.fixture("sent-copy", thread: target, labels: ["SENT"], history: newest + 50,
                                                 body: .fixture()),
                                        .fixture("seen-and-gone", thread: target, labels: ["CATEGORY_UPDATES"], history: 1)],
                                       account: h.account, generation: generation)
        #expect(await h.syncer.runBackfill() == .complete)

        #expect(try h.message("sent-copy") != nil)
        #expect(try h.message("seen-and-gone") == nil)
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(try h.status().generation == generation && h.status().backfillComplete)
    }

    @Test func aSentCopyWithUnknownHistoryStoredInTheResyncSurvivesALaggingWalkAnswer() async throws {
        let h = try SyncHarness(settings: backfillSettings(pageSize: 100))
        let seeded = await h.gmail.seedMailbox(count: 30, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        let target = seeded.threads[5]
        #expect(seeded.archived.contains(target) && !seeded.starred.contains(target))
        await h.gmail.expireAllHistory()
        #expect(try await h.syncer.sync(reason: "launch").kind == "full_resync")
        let generation = try h.status().generation

        // The drainer could not read the sent copy back, so it stored its own with history id 0; the walk's answer
        // comes from a replica that has not seen the send
        _ = try h.store.upsertMessages([.fixture("sent-copy", thread: target, labels: ["SENT"], history: 0,
                                                 body: .fixture())],
                                       account: h.account, generation: generation)
        #expect(await h.syncer.runBackfill() == .complete)

        #expect(try h.message("sent-copy") != nil)
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(try h.status().generation == generation && h.status().backfillComplete)
    }

    @Test func aGoneAnswerKeepsARowRewrittenDuringTheWaitUntilTheResyncSweep() async throws {
        var settings = backfillSettings(pageSize: 100)
        settings.fetchChunk = 5
        let h = try SyncHarness(settings: settings, recording: true)
        let recorder = try #require(h.recorder)
        let seeded = await h.gmail.seedMailbox(count: 30, end: testNow.addingTimeInterval(-3_600))
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        // Why: an archived thread is fetched only by the walk; one of the newest is in its first chunk
        let target = seeded.threads[25]
        #expect(seeded.archived.contains(target) && !seeded.starred.contains(target))
        let members = await h.gmail.messageIDs(inThread: target)
        let touched = try #require(members.first)
        await h.gmail.expireAllHistory()
        #expect(try await h.syncer.sync(reason: "launch").kind == "full_resync")

        let syncer = h.syncer, gmail = h.gmail, store = h.store, account = h.account
        let deleted = Box<Bool>(), keptDuringWalk = Box<Bool>()
        recorder.setBeforeThreadsHook { call, _ in
            guard call.priority == .backfill else { return }
            if deleted.value == true {
                if keptDuringWalk.value == nil {
                    keptDuringWalk.value = (try? store.message(account: account, gmailMessageID: GmailMessageID(touched))) != nil
                }
                return
            }
            guard call.query?.split(separator: ",").contains(Substring(target)) == true else { return }
            // The walk has read the thread's rows: a label change lands and is synced, then Gmail deletes the thread
            await gmail.modifyLabels(messageID: touched, add: ["STARRED"])
            _ = try? await syncer.sync(reason: "poll")
            for id in members { await gmail.deleteMessagePermanently(id) }
            deleted.value = true
        }
        #expect(await h.syncer.runBackfill() == .complete)
        recorder.setBeforeThreadsHook(nil)

        // The gone answer left the rewritten row alone; the end-of-walk sweep removed it as a row of the old generation
        #expect(deleted.value == true && keptDuringWalk.value == true)
        for id in members { #expect(try h.message(id) == nil) }
        try await h.syncer.sync(reason: "poll")
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
        #expect(try h.store.sweepGeneration(account: h.account, olderThan: 2, newerThan: nil) == 0)
    }

    // Gmail moved an older message of an archived thread to another thread, writing no history. The walk reads the
    // old thread first (its newest message is newer), and the old thread may also answer 404 from a lagging replica
    @Test(arguments: [false, true])
    func aMessageMovedToAnotherThreadIsKeptByTheResync(oldThreadAnswersNotFound: Bool) async throws {
        var settings = backfillSettings(pageSize: 100)
        settings.fetchChunk = 1
        let h = try SyncHarness(settings: settings)
        let (moved, thread) = await h.gmail.deliver(subject: "Plans", labels: [])
        let (stays, _) = await h.gmail.deliver(subject: "Re: Plans", labels: [], threadID: thread)
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        #expect(try h.message(moved) != nil)
        #expect(try h.message(stays) != nil)

        await h.gmail.moveMessage(moved, toThread: "rethreaded")
        if oldThreadAnswersNotFound { await h.gmail.failThread(thread, with: .notFound("threads/\(thread)")) }
        await h.gmail.expireAllHistory()
        #expect(try await h.syncer.sync(reason: "launch").kind == "full_resync")
        #expect(await h.syncer.runBackfill() == .complete)
        await h.gmail.failThread(thread, with: nil)

        #expect(try h.message(moved) != nil, "stored again from its new thread")
        let generation = try h.status().generation
        for id in [moved, stays] {
            let copy = try await h.gmail.getMessage(id: id, format: .metadata, metadataHeaders: [], priority: .sync)
            let result = try h.store.upsertMessages([try GmailMapper.messageUpsert(copy, includeBody: false)],
                                                    account: h.account, generation: generation)
            #expect(result.skippedTombstoned == 0, "no deletion marker for a message Gmail still has")
        }
    }

    @Test func aMessageGoneFromItsThreadAndFromGmailIsStillDeletedByTheResync() async throws {
        var settings = backfillSettings(pageSize: 100)
        settings.fetchChunk = 1
        let h = try SyncHarness(settings: settings)
        let (gone, thread) = await h.gmail.deliver(subject: "Plans", labels: [])
        let (stays, _) = await h.gmail.deliver(subject: "Re: Plans", labels: [], threadID: thread)
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)

        await h.gmail.deleteMessagePermanently(gone)
        await h.gmail.expireAllHistory()
        #expect(try await h.syncer.sync(reason: "launch").kind == "full_resync")
        #expect(await h.syncer.runBackfill() == .complete)

        #expect(try h.message(gone) == nil)
        #expect(try h.message(stays) != nil)
        let serverMessages = try await serverMessageIDs(h.gmail)
        #expect(try h.localMessages(among: serverMessages) == serverMessages)
    }

    @Test func messagesUpsertedByTheResyncCarryTheNewGeneration() async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 2)
        try await h.syncer.sync(reason: "launch")
        await h.gmail.expireAllHistory()
        try await h.syncer.sync(reason: "poll")
        #expect(try h.store.sweepGeneration(account: h.account, olderThan: 2, newerThan: nil) == 0)
        #expect(try h.inbox().count == 2)
    }
}
