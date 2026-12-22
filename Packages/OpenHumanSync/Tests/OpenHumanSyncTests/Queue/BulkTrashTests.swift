import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct BulkTrashTests {
    @Test func fiveThousandConversationsTrashInFiveCalls() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(5_000)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        #expect(receipt.operationIDs.count == 1)
        #expect(try h.inbox().isEmpty)

        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.succeeded == 1 && report.failed == 0 && report.gmailCalls == 5)
        #expect(await h.gmail.callCount(.batchModify) == 5)
        #expect(await h.gmail.callCount(.trashMessage) == 0)
        #expect(await h.gmail.unitsUsed == 5 * QuotaCost.units(.batchModify))
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .succeeded)
        for thread in [threads[0], threads[2_500], threads[4_999]] {
            let labels = await h.serverLabels(ofThread: thread)
            #expect(labels.contains("TRASH") && !labels.contains("INBOX"))
        }
        #expect(try h.inbox().isEmpty)
    }

    @Test func aRateLimitedBulkTrashResumesWhereItStopped() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(2_500)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let op = try #require(receipt.operationIDs.first)
        await h.gmail.afterNext(.batchModify) { gmail in gmail.failNext(.batchModify, with: .rateLimited(retryAfter: nil)) }
        let drainer = h.drainer(api: h.gmail)

        let first = await drainer.drainOnce()
        #expect(first.released == 1 && first.succeeded == 0)
        let stopped = try #require(try h.store.operation(op))
        #expect(stopped.status == .pending && stopped.attempts == 0)
        #expect(stopped.lastErrorCode == MailStore.partlyApplied)
        #expect(MailStore.targetIDs(of: stopped.payload)?.count == 1_500)
        #expect((await h.serverLabels(ofThread: threads[0])).contains("TRASH"))
        #expect(!(await h.serverLabels(ofThread: threads[2_499])).contains("TRASH"))
        #expect(try h.inbox().isEmpty)

        await h.gmail.resetAccounting()
        h.instant.advance(by: OperationDrainer.defaultRateLimitRetry)
        let second = await drainer.drainOnce()
        #expect(second.succeeded == 1)
        #expect(await h.gmail.callCount(.batchModify) == 2)
        #expect(try h.store.operation(op)?.status == .succeeded)
        for thread in [threads[0], threads[999], threads[1_000], threads[2_499]] {
            #expect((await h.serverLabels(ofThread: thread)).contains("TRASH"))
        }
        try await h.syncer.sync(reason: "poll")
        #expect(try h.inbox().isEmpty)
    }

    @Test func aSendQueuedAfterABulkTrashGoesFirst() async throws {
        let h = try await WriteHarness(clock: sendClock(), threads: 0)
        let threads = try await h.seedMany(2_500)
        let drainer = h.drainer(api: h.gmail)
        let draft = try h.newDraft()
        try await h.upload(draft, drainer: drainer)
        _ = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let receipt = try h.store.send(draft, undoWindow: .seconds(10), origin: .app)
        h.advancePast(receipt)
        await h.gmail.resetAccounting()

        let report = await drainer.drainOnce()
        #expect(report.failed == 0)
        let log = await h.gmail.callLog.filter { $0 == .sendDraft || $0 == .batchModify }
        #expect(log == [.sendDraft, .batchModify, .batchModify, .batchModify])
        #expect(try h.draft(draft).state == .sent)
    }

    @Test func aSendThatBecomesReadyMidwayRunsBetweenChunks() async throws {
        let h = try await WriteHarness(clock: sendClock(), threads: 0)
        let threads = try await h.seedMany(2_500)
        let trash = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let draft = try h.newDraft()
        let receipt = try h.store.send(draft, undoWindow: .seconds(10), origin: .app)
        let clock = h.instant
        // The send's window ends while the first chunk is in Gmail. The store stamps the window from the wall clock and
        // the drainer reads the injected one, so a fixed step would fall short when the setup above ran slowly; step
        // to just past the stamped end instead
        await h.gmail.afterNext(.batchModify) { _ in
            clock.advance(by: .seconds(max(0, receipt.sendAfter.timeIntervalSince(clock.now)) + 1))
        }

        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.failed == 0)
        let log = await h.gmail.callLog.filter { $0 == .sendDraft || $0 == .batchModify }
        #expect(log == [.batchModify, .sendDraft, .batchModify, .batchModify])
        #expect(try h.draft(draft).state == .sent)
        #expect(try h.store.operation(trash.operationIDs[0])?.status == .succeeded)
        #expect((await h.serverLabels(ofThread: threads[2_499])).contains("TRASH"))
    }

    @Test func oneRefusedMessageFailsAloneAndTheNoticeCountsOnlyIt() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(1_200)
        let refusedThread = threads[1_100]
        let refused = try #require(await h.gmail.messageIDs(inThread: refusedThread).first)
        await h.gmail.failBatchModify(ofMessage: refused, with: .badRequest(reason: "invalidArgument", message: "Invalid id"))
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let events = EventLog()

        let report = await h.drainer(api: h.gmail, events: events).drainOnce()
        #expect(report.failed == 1)
        #expect(await h.gmail.callCount(.batchModify) < 25)
        let original = try #require(try h.store.operation(receipt.operationIDs[0]))
        #expect(original.status == .succeeded)
        #expect(MailStore.targetIDs(of: original.payload)?.count == 1_199)
        let failed = try #require(events.failedOperations.first)
        #expect(events.failedOperations.count == 1)
        #expect(failed.id != original.id && failed.status == .failed && failed.lastErrorCode == "bad_request")
        #expect(MailStore.targetIDs(of: failed.payload) == [GmailMessageID(refused)])
        #expect(try h.ops([.failed]).map(\.id) == [failed.id])

        #expect(try h.inbox() == [refusedThread])
        #expect((await h.serverLabels(ofThread: threads[0])).contains("TRASH"))
        #expect((await h.serverLabels(ofThread: threads[1_199])).contains("TRASH"))
        #expect(!(await h.serverLabels(ofThread: refusedThread)).contains("TRASH"))
    }

    @Test func twoAdjacentRefusedMessagesFailAloneAndTheRestIsTrashed() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(1_200)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        // The last two messages of the first chunk: halving the chunk ends with exactly these two as a pair, so a
        // drainer that fails the request when both halves of a pair are refused would fail the whole chunk here
        let targets = try targetsOf(h, receipt.operationIDs[0])
        #expect(targets.count == 1_200)
        let refused = [targets[998], targets[999]]
        for id in refused {
            // A refusal that does not name the message, so the drainer has to tell it from a bad request
            await h.gmail.failBatchModify(ofMessage: id.rawValue, with: .badRequest(reason: "failedPrecondition",
                                                                                    message: "Precondition check failed."))
        }
        let refusedThreads = Set(try h.store.gmailThreadIDs(account: h.account, messages: refused).map(\.rawValue))
        #expect(refusedThreads.count == 2)
        let events = EventLog()

        let report = await h.drainer(api: h.gmail, events: events).drainOnce()
        #expect(report.failed == 1 && report.succeeded == 0)
        #expect(await h.gmail.callCount(.batchModify) < 80)
        let original = try #require(try h.store.operation(receipt.operationIDs[0]))
        #expect(original.status == .succeeded)
        #expect(MailStore.targetIDs(of: original.payload)?.count == 1_198)
        let failed = try #require(events.failedOperations.first)
        #expect(events.failedOperations.count == 1)
        let failedIDs = Set((MailStore.targetIDs(of: failed.payload) ?? []).map(\.rawValue))
        #expect(failedIDs == Set(refused.map(\.rawValue)))
        #expect(Set(try h.inbox()) == refusedThreads)
        for index in [0, 997, 1_000, 1_199] {
            #expect((await h.serverLabels(ofThread: threads[index])).contains("TRASH"))
        }
        for thread in refusedThreads {
            #expect(!(await h.serverLabels(ofThread: thread)).contains("TRASH"))
        }
    }

    @Test func messagesDoneBeforeATransientErrorInAChunkAreRecordedForTheRetry() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(8)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let op = try #require(receipt.operationIDs.first)
        let targets = try targetsOf(h, op)
        // The last message is refused, so the chunk is probed one id from each end. The first probe succeeds and
        // then Gmail rate-limits the second one: the first message is done and must not be sent again
        await h.gmail.failBatchModify(ofMessage: targets[7].rawValue, with: .badRequest(reason: "failedPrecondition",
                                                                                         message: "Precondition check failed."))
        await h.gmail.afterNext(.batchModify) { gmail in gmail.failNext(.batchModify, with: .rateLimited(retryAfter: nil)) }
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)

        let first = await drainer.drainOnce()
        #expect(first.released == 1 && first.failed == 0)
        let stopped = try #require(try h.store.operation(op))
        #expect(stopped.status == .pending && stopped.attempts == 0)
        #expect(stopped.lastErrorCode == MailStore.partlyApplied && stopped.lastErrorMessage == "1 messages done")
        #expect(MailStore.targetIDs(of: stopped.payload)?.map(\.rawValue) == targets.dropFirst().map(\.rawValue))
        #expect((await h.serverLabels(ofThread: try threadOf(h, targets[0]))).contains("TRASH"))

        // The retry sends only the seven that are left, and sets the refused one apart
        await h.gmail.resetAccounting()
        h.instant.advance(by: OperationDrainer.defaultRateLimitRetry)
        let second = await drainer.drainOnce()
        #expect(second.failed == 1)
        let original = try #require(try h.store.operation(op))
        #expect(original.status == .succeeded)
        #expect(MailStore.targetIDs(of: original.payload)?.count == 7)
        let failed = try #require(events.failedOperations.first)
        #expect(MailStore.targetIDs(of: failed.payload) == [targets[7]])
        #expect(try h.inbox() == [try threadOf(h, targets[7])])
    }

    @Test func aRefusalOfTheWholeRequestAfterSomeMessagesWereDoneKeepsThemDone() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(8)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let targets = try targetsOf(h, receipt.operationIDs[0])
        // The last message is refused, so the chunk is probed one id from each end. The first probe succeeds, then
        // Gmail refuses the rest of the request itself (a missing scope): only the message done before it stays done
        await h.gmail.failBatchModify(ofMessage: targets[7].rawValue, with: .badRequest(reason: "failedPrecondition",
                                                                                         message: "Precondition check failed."))
        await h.gmail.afterNext(.batchModify) { gmail in
            gmail.failNext(.batchModify, with: .forbidden(reason: "insufficientPermissions", message: "scope"))
        }
        let events = EventLog()

        let report = await h.drainer(api: h.gmail, events: events).drainOnce()
        #expect(report.failed == 1)
        let original = try #require(try h.store.operation(receipt.operationIDs[0]))
        #expect(original.status == .succeeded)
        #expect(MailStore.targetIDs(of: original.payload) == [targets[0]])
        let failed = try #require(events.failedOperations.first)
        #expect(events.failedOperations.count == 1)
        #expect(Set((MailStore.targetIDs(of: failed.payload) ?? []).map(\.rawValue)) == Set(targets.dropFirst().map(\.rawValue)))
        let remaining = Set(try h.inbox())
        #expect(remaining == Set(threads).subtracting([try threadOf(h, targets[0])]))
        #expect((await h.serverLabels(ofThread: try threadOf(h, targets[0]))).contains("TRASH"))
    }

    @Test func aBadRequestForEveryMessageFailsWholeAfterTwoProbes() async throws {
        let h = try await WriteHarness(threads: 3)
        for thread in h.threads {
            for id in await h.gmail.messageIDs(inThread: thread) {
                await h.gmail.failBatchModify(ofMessage: id, with: .badRequest(reason: "invalidArgument",
                                                                               message: "Invalid label"))
            }
        }
        let receipt = try h.store.apply(.trash(try h.threads.map(h.ref)), origin: .app)
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.failed == 1)
        #expect(await h.gmail.callCount(.batchModify) == 3)
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .failed)
        #expect(Set(try h.inbox()) == Set(h.threads))
    }

    @Test func aBulkTrashStopsBetweenChunksAtThePassDeadline() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(2_500)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        let op = try #require(receipt.operationIDs.first)
        let clock = h.instant
        let deadline = clock.now.addingTimeInterval(20)
        await h.gmail.afterNext(.batchModify) { _ in clock.advance(by: .seconds(30)) }
        let drainer = h.drainer(api: h.gmail)

        let cut = await drainer.drainOnce(deadline: deadline)
        #expect(cut.released == 1 && cut.succeeded == 0 && cut.failed == 0)
        #expect(await h.gmail.callCount(.batchModify) == 1)
        let stopped = try #require(try h.store.operation(op))
        #expect(stopped.status == .pending && stopped.attempts == 0)
        #expect(stopped.lastErrorCode == MailStore.partlyApplied && stopped.lastErrorMessage == "1000 messages done")
        #expect(MailStore.targetIDs(of: stopped.payload)?.count == 1_500)
        #expect(try h.inbox().isEmpty)

        let rest = await drainer.drainOnce()
        #expect(rest.succeeded == 1)
        #expect(await h.gmail.callCount(.batchModify) == 3)
        #expect((await h.serverLabels(ofThread: threads[2_499])).contains("TRASH"))
    }

    @Test func aRetryKeepsTheDoneCountAndShowsItsOwnError() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(1_500)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        await h.gmail.afterNext(.batchModify) { gmail in
            gmail.failNext(.batchModify, with: .server(status: 503, message: "backend"))
        }
        _ = await h.drainer(api: h.gmail).drainOnce()
        let retrying = try #require(try h.store.operation(receipt.operationIDs[0]))
        #expect(retrying.status == .pending && retrying.attempts == 1)
        #expect(retrying.lastErrorCode == MailStore.partlyApplied)
        #expect(retrying.lastErrorMessage == "1000 messages done; server")
    }

    @Test func aRequestGmailRefusesWholeFailsWholeWithoutSearching() async throws {
        let h = try await WriteHarness(threads: 3)
        let receipt = try h.store.apply(.trash(try h.threads.map(h.ref)), origin: .app)
        await h.gmail.failNext(.batchModify, with: .forbidden(reason: "insufficientPermissions", message: "scope"))
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.failed == 1)
        #expect(await h.gmail.callCount(.batchModify) == 1)
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .failed)
        #expect(Set(try h.inbox()) == Set(h.threads))
    }

    @Test func undoOfABulkTrashPutsEveryConversationBack() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(1_500)
        let drainer = h.drainer(api: h.gmail)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(await h.gmail.callCount(.batchModify) == 2)

        let undo = try #require(try h.store.undo(receipt, origin: .app))
        #expect(try h.inThreadsOfInbox(threads) == threads.count)
        await h.gmail.resetAccounting()
        #expect(await drainer.drainOnce().succeeded == undo.operationIDs.count)
        // Untrash, then the Inbox step: two chunks each
        #expect(await h.gmail.callCount(.batchModify) == 4)
        #expect(await h.gmail.callCount(.untrashMessage) == 0)
        for thread in [threads[0], threads[1_499]] {
            let labels = await h.serverLabels(ofThread: thread)
            #expect(!labels.contains("TRASH") && labels.contains("INBOX"))
        }
        try await h.syncer.sync(reason: "poll")
        #expect(try h.inThreadsOfInbox(threads) == threads.count)
    }

    @Test func undoOfAPartlyAppliedBulkTrashUndoesTheDoneMessagesToo() async throws {
        let h = try await WriteHarness(threads: 0)
        let threads = try await h.seedMany(2_500)
        let receipt = try h.store.apply(.trash(try threads.map(h.ref)), origin: .app)
        await h.gmail.afterNext(.batchModify) { gmail in gmail.failNext(.batchModify, with: .rateLimited(retryAfter: nil)) }
        let drainer = h.drainer(api: h.gmail)
        #expect(await drainer.drainOnce().released == 1)
        #expect((await h.serverLabels(ofThread: threads[0])).contains("TRASH"))

        // The op is pending and was never retried, but Gmail has a thousand of its messages: undo must not cancel it
        let undo = try #require(try h.store.undo(receipt, origin: .app))
        #expect(!undo.operationIDs.isEmpty)
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .pending)
        #expect(try h.inThreadsOfInbox(threads) == threads.count)

        h.instant.advance(by: OperationDrainer.defaultRateLimitRetry)
        await drainer.drainOnce()
        #expect(try h.ops([.pending, .inFlight, .failed]).isEmpty)
        for thread in [threads[0], threads[1_200], threads[2_499]] {
            let labels = await h.serverLabels(ofThread: thread)
            #expect(!labels.contains("TRASH") && labels.contains("INBOX"))
        }
        try await h.syncer.sync(reason: "poll")
        #expect(try h.inThreadsOfInbox(threads) == threads.count)
    }

    @Test func sendAndDraftOpsClaimAheadOfOlderLabelWork() async throws {
        let h = try await WriteHarness(clock: sendClock(), threads: 2)
        _ = try h.store.apply(.archive([try h.ref(h.threads[0])]), origin: .app)
        let draft = try h.newDraft()
        let upload = try h.store.saveDraftRemotely(draft)
        _ = try h.store.apply(.archive([try h.ref(h.threads[1])]), origin: .app)
        let claimed = try h.store.claimReadyOperations(account: h.account, now: Date().addingTimeInterval(60), limit: 10,
                                                       ownerID: "test")
        #expect(claimed.first?.id == upload)
        #expect(claimed.dropFirst().allSatisfy { $0.kind == .modifyLabels })
        #expect(claimed.dropFirst().map(\.id.rawValue) == claimed.dropFirst().map(\.id.rawValue).sorted())
    }
}

private func targetsOf(_ h: WriteHarness, _ op: OperationID) throws -> [GmailMessageID] {
    let item = try #require(try h.store.operation(op))
    return try #require(MailStore.targetIDs(of: item.payload))
}

private func threadOf(_ h: WriteHarness, _ message: GmailMessageID) throws -> String {
    try #require(try h.store.gmailThreadIDs(account: h.account, messages: [message]).first).rawValue
}

extension WriteHarness {
    /// Adds `count` one-message conversations to Gmail and to the store directly, without a full sync.
    func seedMany(_ count: Int) async throws -> [String] {
        let threads = await gmail.seedInbox(count: count)
        let generation = try store.syncStatus(account: account).generation
        var batch: [MessageUpsert] = []
        for thread in threads {
            for id in await gmail.messageIDs(inThread: thread) {
                let message = try await gmail.getMessage(id: id, format: .full, metadataHeaders: [], priority: .queue)
                batch.append(try GmailMapper.messageUpsert(message, includeBody: false))
            }
            if batch.count >= 500 {
                _ = try store.upsertMessages(batch, account: account, generation: generation)
                batch = []
            }
        }
        if !batch.isEmpty { _ = try store.upsertMessages(batch, account: account, generation: generation) }
        await gmail.resetAccounting()
        return threads
    }

    /// How many of these conversations the local Inbox shows, reading every page of it.
    func inThreadsOfInbox(_ threads: [String]) throws -> Int {
        let wanted = Set(threads)
        var count = 0
        var cursor: ThreadCursor?
        repeat {
            let page = try store.threadPage(view: .system(account, .inbox), after: cursor, limit: 500)
            count += page.items.filter { wanted.contains($0.ref.gmailThreadID.rawValue) }.count
            cursor = page.nextCursor
        } while cursor != nil
        return count
    }
}
